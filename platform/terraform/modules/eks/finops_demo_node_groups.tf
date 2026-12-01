# ------------------------------------------------------------------------------
# FinOps demo node groups (off by default)
# Dedicated, tainted node groups that model an oversized fleet for the FinOps
# rightsizing demos. Nothing here is created unless
# enable_finops_demo_node_groups = true, so a normal plan is unchanged.
# Each group is labelled finops-group=<key> and tainted finops-group=<key>:NoSchedule
# so only workloads that opt in can land on it. See demos/finops/README.md.
# ------------------------------------------------------------------------------

variable "enable_finops_demo_node_groups" {
  description = "Create the dedicated FinOps demo node groups"
  type        = bool
  default     = false
}

variable "finops_demo_node_groups" {
  description = "FinOps demo node groups keyed by node group name"
  type = map(object({
    key            = string
    instance_types = list(string)
    capacity_type  = string
    ami_type       = string
    size           = number
  }))
  default = {
    "finops-web-ng"       = { key = "web", instance_types = ["m6i.2xlarge"], capacity_type = "ON_DEMAND", ami_type = "AL2023_x86_64_STANDARD", size = 2 }
    "finops-worker-ng"    = { key = "worker", instance_types = ["c6i.2xlarge"], capacity_type = "ON_DEMAND", ami_type = "AL2023_x86_64_STANDARD", size = 2 }
    "finops-analytics-ng" = { key = "analytics", instance_types = ["r6i.2xlarge"], capacity_type = "ON_DEMAND", ami_type = "AL2023_x86_64_STANDARD", size = 2 }
    "finops-batch-ng"     = { key = "batch", instance_types = ["m6i.xlarge"], capacity_type = "ON_DEMAND", ami_type = "AL2023_x86_64_STANDARD", size = 2 }
    "finops-api-x86-ng"   = { key = "api", instance_types = ["m6i.xlarge"], capacity_type = "ON_DEMAND", ami_type = "AL2023_x86_64_STANDARD", size = 2 }
  }
}

variable "finops_demo_tags" {
  description = "Extra tags for the FinOps demo node groups (for example run_token and Expires)"
  type        = map(string)
  default     = {}
}

resource "aws_eks_node_group" "finops_demo" {
  for_each = var.enable_finops_demo_node_groups ? var.finops_demo_node_groups : {}

  cluster_name    = aws_eks_cluster.main.name
  node_group_name = each.key
  node_role_arn   = aws_iam_role.node_group.arn
  subnet_ids      = var.node_subnet_ids

  instance_types = each.value.instance_types
  capacity_type  = each.value.capacity_type
  ami_type       = each.value.ami_type
  disk_size      = 20

  scaling_config {
    desired_size = each.value.size
    min_size     = each.value.size
    max_size     = each.value.size
  }

  update_config {
    max_unavailable = 1
  }

  labels = {
    "finops-demo"  = "true"
    "finops-group" = each.value.key
  }

  taint {
    key    = "finops-group"
    value  = each.value.key
    effect = "NO_SCHEDULE"
  }

  tags = merge(local.common_tags, var.finops_demo_tags, {
    Component = "finops-demo-node-group"
  })

  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy_attachment.node_ecr,
  ]
}
