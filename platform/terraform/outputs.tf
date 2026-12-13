# --- VPC ---

output "vpc_id" {
  description = "VPC ID"
  value       = module.vpc.vpc_id
}

output "vpc_cidr_block" {
  description = "VPC CIDR block"
  value       = module.vpc.vpc_cidr_block
}

output "public_subnet_ids" {
  description = "Public subnet IDs"
  value       = module.vpc.public_subnet_ids
}

output "private_subnet_ids" {
  description = "Private subnet IDs"
  value       = module.vpc.private_subnet_ids
}

# --- EKS ---

output "cluster_name" {
  description = "EKS cluster name"
  value       = var.cluster_name
}

output "cluster_endpoint" {
  description = "EKS cluster API endpoint"
  value       = try(module.eks[0].cluster_endpoint, null)
}

output "cluster_certificate_authority" {
  description = "Base64-encoded cluster CA certificate"
  value       = try(module.eks[0].cluster_certificate_authority, null)
}

output "cluster_version" {
  description = "Kubernetes version"
  value       = try(module.eks[0].cluster_version, null)
}

output "oidc_provider_arn" {
  description = "ARN of the OIDC provider for IRSA"
  value       = try(module.eks[0].oidc_provider_arn, null)
}

output "oidc_provider_url" {
  description = "URL of the OIDC provider"
  value       = try(module.eks[0].oidc_provider_url, null)
}

output "ebs_csi_driver_role_arn" {
  description = "IAM role ARN for the EBS CSI driver"
  value       = try(module.eks[0].ebs_csi_driver_role_arn, null)
}

# --- ECR ---

output "ecr_repository_urls" {
  description = "Map of service name to ECR repository URL"
  value       = module.ecr.repository_urls
}

output "karpenter_controller_role_arn" {
  description = "IAM role ARN the Karpenter controller assumes via IRSA"
  value       = try(module.eks[0].karpenter_controller_role_arn, null)
}

output "karpenter_node_instance_profile" {
  description = "Instance profile Karpenter launches nodes with"
  value       = try(module.eks[0].karpenter_node_instance_profile, null)
}

output "karpenter_interruption_queue" {
  description = "SQS queue carrying Spot interruption and rebalance notices"
  value       = try(module.eks[0].karpenter_interruption_queue, null)
}
