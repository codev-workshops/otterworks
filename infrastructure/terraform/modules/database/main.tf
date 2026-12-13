# ------------------------------------------------------------------------------
# OtterWorks Database Module
# DynamoDB tables
# ------------------------------------------------------------------------------

locals {
  common_tags = {
    Module  = "database"
    Project = var.project
  }
}

# --- DynamoDB: File Metadata ---

resource "aws_dynamodb_table" "file_metadata" { # nosemgrep: terraform.aws.security.aws-dynamodb-table-unencrypted.aws-dynamodb-table-unencrypted
  name         = "${var.project}-file-metadata-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  server_side_encryption {
    enabled = true
  }

  attribute {
    name = "id"
    type = "S"
  }

  attribute {
    name = "owner_id"
    type = "S"
  }

  attribute {
    name = "folder_id"
    type = "S"
  }

  global_secondary_index {
    name            = "owner-index"
    hash_key        = "owner_id"
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "folder-index"
    hash_key        = "folder_id"
    projection_type = "ALL"
  }

  point_in_time_recovery {
    enabled = var.environment != "dev"
  }

  tags = merge(local.common_tags, {
    Service = "file-service"
  })
}

# --- DynamoDB: Audit Events ---

resource "aws_dynamodb_table" "audit_events" { # nosemgrep: terraform.aws.security.aws-dynamodb-table-unencrypted.aws-dynamodb-table-unencrypted
  name         = "${var.project}-audit-events-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  server_side_encryption {
    enabled = true
  }

  attribute {
    name = "id"
    type = "S"
  }

  attribute {
    name = "timestamp"
    type = "S"
  }

  attribute {
    name = "user_id"
    type = "S"
  }

  global_secondary_index {
    name            = "user-index"
    hash_key        = "user_id"
    range_key       = "timestamp"
    projection_type = "ALL"
  }

  attribute {
    name = "date_partition"
    type = "S"
  }

  global_secondary_index {
    name            = "timestamp-index"
    hash_key        = "date_partition"
    range_key       = "timestamp"
    projection_type = "ALL"
  }

  point_in_time_recovery {
    enabled = true
  }

  tags = merge(local.common_tags, {
    Service = "audit-service"
  })
}

# --- DynamoDB: Notifications ---

resource "aws_dynamodb_table" "notifications" { # nosemgrep: terraform.aws.security.aws-dynamodb-table-unencrypted.aws-dynamodb-table-unencrypted
  name         = "${var.project}-notifications-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  server_side_encryption {
    enabled = true
  }

  attribute {
    name = "id"
    type = "S"
  }

  attribute {
    name = "userId"
    type = "S"
  }

  attribute {
    name = "createdAt"
    type = "S"
  }

  global_secondary_index {
    name            = "userId-createdAt-index"
    hash_key        = "userId"
    range_key       = "createdAt"
    projection_type = "ALL"
  }

  point_in_time_recovery {
    enabled = var.environment != "dev"
  }

  tags = merge(local.common_tags, {
    Service = "notification-service"
  })
}

# --- DynamoDB: Folders (file-service) ---

resource "aws_dynamodb_table" "folders" { # nosemgrep: terraform.aws.security.aws-dynamodb-table-unencrypted.aws-dynamodb-table-unencrypted
  name         = "${var.project}-folders-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  server_side_encryption {
    enabled = true
  }

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = var.environment != "dev"
  }

  tags = merge(local.common_tags, {
    Service = "file-service"
  })
}

# --- DynamoDB: File Versions (file-service) ---

resource "aws_dynamodb_table" "file_versions" { # nosemgrep: terraform.aws.security.aws-dynamodb-table-unencrypted.aws-dynamodb-table-unencrypted
  name         = "${var.project}-file-versions-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "file_id"
  range_key    = "version"

  server_side_encryption {
    enabled = true
  }

  attribute {
    name = "file_id"
    type = "S"
  }

  attribute {
    name = "version"
    type = "N"
  }

  point_in_time_recovery {
    enabled = var.environment != "dev"
  }

  tags = merge(local.common_tags, {
    Service = "file-service"
  })
}

# --- DynamoDB: File Shares (file-service) ---

resource "aws_dynamodb_table" "file_shares" { # nosemgrep: terraform.aws.security.aws-dynamodb-table-unencrypted.aws-dynamodb-table-unencrypted
  name         = "${var.project}-file-shares-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  server_side_encryption {
    enabled = true
  }

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = var.environment != "dev"
  }

  tags = merge(local.common_tags, {
    Service = "file-service"
  })
}
