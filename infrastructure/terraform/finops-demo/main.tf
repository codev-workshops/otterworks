locals {
  tags = {
    demo      = "finops-idle"
    run_token = var.run_token
    Expires   = var.expires
    ManagedBy = "terraform"
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}
