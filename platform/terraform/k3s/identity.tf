variable "enable_workload_identity" {
  description = "Register the public k3s OIDC discovery endpoint once it serves TLS"
  type        = bool
  default     = false
}

data "aws_route53_zone" "demo" {
  name         = "otterworks.app."
  private_zone = false
}

resource "aws_route53_record" "tenant_wildcard" {
  zone_id = data.aws_route53_zone.demo.zone_id
  name    = "*.demo.otterworks.app"
  type    = "A"
  ttl     = 60
  records = [aws_eip.node.public_ip]
}

resource "aws_route53_record" "oidc" {
  zone_id = data.aws_route53_zone.demo.zone_id
  name    = trimprefix(var.oidc_issuer, "https://")
  type    = "A"
  ttl     = 60
  records = [aws_eip.node.public_ip]
}

resource "aws_iam_openid_connect_provider" "k3s" {
  count          = var.enable_workload_identity ? 1 : 0
  url            = var.oidc_issuer
  client_id_list = ["sts.amazonaws.com"]
}
