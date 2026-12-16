variable "aws_region" {
  description = "AWS region for resources"
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Environment name (dev, staging, prod)"
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "Environment must be one of: dev, staging, prod."
  }
}

variable "cluster_name" {
  description = "Name for the EKS cluster"
  type        = string
  default     = "otterworks-dev"
}

variable "enable_legacy_eks" {
  description = "Only for the legacy EKS recovery path; k3s has its own state"
  type        = bool
  default     = false
}

variable "cluster_version" {
  description = "Kubernetes version"
  type        = string
  default     = "1.32"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "az_count" {
  description = "Number of availability zones"
  type        = number
  default     = 2
}

variable "enable_nat_gateway" {
  description = "Whether to create a NAT gateway (adds ~$32/mo cost)"
  type        = bool
  default     = false
}

variable "node_instance_types" {
  description = "Instance types for EKS node group"
  type        = list(string)
  default     = ["t3.large"]
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT"
  type        = string
  default     = "ON_DEMAND"
}

variable "node_desired_size" {
  description = "Desired number of nodes"
  type        = number
  default     = 2
}

variable "node_min_size" {
  description = "Minimum number of nodes"
  type        = number
  default     = 1
}

variable "node_max_size" {
  description = "Maximum number of nodes"
  type        = number
  default     = 4
}

variable "ecr_prefix" {
  description = "Prefix for ECR repository names"
  type        = string
  default     = "otterworks/"
}

variable "branch_ecr_prefix" {
  description = "Prefix for isolated branch-build ECR repositories"
  type        = string
  default     = "otterworks-branch/"
}

variable "creator_tag" {
  description = "Value of the `creator` tag applied to every resource in this layer"
  type        = string
  default     = "partner-workshops"
}
