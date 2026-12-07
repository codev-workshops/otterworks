output "volume_ids" {
  value = aws_ebs_volume.detached[*].id
}

output "db_instance_id" {
  value = one(aws_db_instance.idle[*].identifier)
}

output "nat_gateway_id" {
  value = one(aws_nat_gateway.idle[*].id)
}

output "archive_bucket" {
  value = one(aws_s3_bucket.archive[*].bucket)
}
