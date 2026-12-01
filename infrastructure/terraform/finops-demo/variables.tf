variable "region" {
  type    = string
  default = "us-east-1"
}

variable "enable_finops_demo_idle_resources" {
  description = "Create the idle EBS, RDS and NAT resources used by the FinOps idle-resource demo."
  type        = bool
  default     = false
}

variable "enable_finops_demo_s3_archive" {
  description = "Create the S3 archive bucket used by the FinOps storage-tiering demo."
  type        = bool
  default     = false
}

variable "archive_bucket_name" {
  type    = string
  default = "otterworks-finops-archive"
}

variable "run_token" {
  description = "Value of the run_token tag on every resource, used to find and remove them."
  type        = string
  default     = "finops-demo"
}

variable "expires" {
  description = "Value of the Expires tag on every resource."
  type        = string
  default     = ""
}
