mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}
mock_provider "archive" {}
mock_provider "random" {}

variables {
  run_token         = "lp-20261005-tf"
  builder_role_name = "mock-shared-builder"
}

run "builder_policy_default" {
  command = plan

  assert {
    condition     = length(data.aws_iam_role.builder) == 1 && length(aws_iam_role_policy_attachment.builder) == 1
    error_message = "By default the run must look up the builder role and attach its policy at builder[0]."
  }

  assert {
    condition     = data.aws_iam_role.builder[0].name == var.builder_role_name && aws_iam_role_policy_attachment.builder[0].role == var.builder_role_name
    error_message = "The default attachment must target builder_role_name."
  }
}

run "builder_policy_disabled" {
  command = plan

  variables {
    attach_builder_policy = false
  }

  assert {
    condition     = length(data.aws_iam_role.builder) == 0 && length(aws_iam_role_policy_attachment.builder) == 0
    error_message = "attach_builder_policy = false must skip both the shared role lookup and its attachment."
  }

  assert {
    condition     = aws_iam_policy.builder.name == "lp-20261005-tf-builder"
    error_message = "The run-scoped policy is still created when the attachment is disabled."
  }
}
