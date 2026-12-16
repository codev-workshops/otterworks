terraform {
  required_version = ">= 1.7.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.40"
    }
  }

  backend "s3" {
    bucket = "otterworks-terraform-state"
    key    = "platform/k3s/terraform.tfstate"
    region = "us-east-1"
  }
}

variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "availability_zone" {
  type    = string
  default = "us-east-1a"
}

variable "k3s_version" {
  type    = string
  default = "v1.35.9+k3s1"
}

variable "oidc_issuer" {
  type    = string
  default = "https://oidc.otterworks.app"
}

variable "branch_ecr_prefix" {
  description = "Prefix for ECR repositories containing tenant branch images."
  type        = string
  default     = "otterworks-branch/"
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "otterworks"
      Environment = "dev"
      Layer       = "k3s"
      ManagedBy   = "terraform"
    }
  }
}

data "terraform_remote_state" "platform" {
  backend = "s3"
  config = {
    bucket = "otterworks-terraform-state"
    key    = "platform/terraform.tfstate"
    region = "us-east-1"
  }
}

data "aws_subnet" "public" {
  vpc_id            = data.terraform_remote_state.platform.outputs.vpc_id
  availability_zone = var.availability_zone

  filter {
    name   = "subnet-id"
    values = data.terraform_remote_state.platform.outputs.public_subnet_ids
  }
}

data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_caller_identity" "current" {}

resource "aws_security_group" "node" {
  name        = "otterworks-dev-k3s"
  description = "Public web ingress; administration through SSM"
  vpc_id      = data.aws_subnet.public.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "web" {
  for_each          = toset(["80", "443"])
  security_group_id = aws_security_group.node.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
}

resource "aws_vpc_security_group_egress_rule" "node" {
  security_group_id = aws_security_group.node.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_iam_role" "node" {
  name = "otterworks-dev-k3s-node"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "ecr" {
  name = "otterworks-ecr-pull"
  role = aws_iam_role.node.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # The kubelet ECR credential provider requires this account-wide API;
        # layer and image reads are restricted to the repositories below.
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken" # nosemgrep: terraform.lang.security.iam.no-iam-creds-exposure.no-iam-creds-exposure
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]
        Resource = [
          "arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/otterworks/*",
          "arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.branch_ecr_prefix}*",
          "arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/otterworks-odl/*",
        ]
      }
    ]
  })
}

resource "aws_iam_instance_profile" "node" {
  name = aws_iam_role.node.name
  role = aws_iam_role.node.name
}

# Keep the existing encrypted data volume on the default EBS KMS key.
resource "aws_ebs_volume" "data" { # nosemgrep: terraform.aws.security.aws-ebs-volume-encrypted-with-cmk.aws-ebs-volume-encrypted-with-cmk
  availability_zone = var.availability_zone
  size              = 100
  type              = "gp3"
  encrypted         = true

  lifecycle {
    prevent_destroy = true
  }

  tags = { Name = "otterworks-dev-k3s-data" }
}

# Public networking is needed for bootstrap before EIP association and for
# direct web ingress afterwards. Only 80/443 are open; administration is via SSM.
resource "aws_instance" "node" { # nosemgrep: terraform.aws.security.aws-ec2-has-public-ip.aws-ec2-has-public-ip
  ami                         = data.aws_ssm_parameter.ami.value
  instance_type               = "m6a.2xlarge"
  subnet_id                   = data.aws_subnet.public.id
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.node.id]
  iam_instance_profile        = aws_iam_instance_profile.node.name
  user_data = templatefile("${path.module}/bootstrap.sh.tftpl", {
    data_volume = replace(aws_ebs_volume.data.id, "-", "")
    k3s_version = var.k3s_version
    oidc_issuer = var.oidc_issuer
    registry    = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
    region      = var.aws_region
  })

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
    volume_size = 30
  }

  lifecycle {
    ignore_changes = [ami, user_data]
  }

  tags = { Name = "otterworks-dev-k3s" }
}

resource "aws_volume_attachment" "data" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.data.id
  instance_id = aws_instance.node.id
}

resource "aws_eip" "node" {
  domain = "vpc"
  tags   = { Name = "otterworks-dev-k3s" }
}

resource "aws_eip_association" "node" {
  allocation_id = aws_eip.node.id
  instance_id   = aws_instance.node.id
}

output "instance_id" {
  value = aws_instance.node.id
}

output "public_ip" {
  value = aws_eip.node.public_ip
}

output "security_group_id" {
  value = aws_security_group.node.id
}
