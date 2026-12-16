# The separate identities GitHub Actions uses to ship golden and branch tenants.
#
# The main role may publish golden images and read the passcode for the main
# deployment. The branch role can publish only in its separate ECR namespace and
# has no passcode access; branch deployment authenticates directly to the
# dashboard with a GitHub OIDC token. Neither role gets EKS, RDS or control-table
# writes because the dashboard runner holds that authority behind validation and
# an audit trail.
#
# Federated (OIDC) rather than an IAM user: a workflow exchanges a short-lived
# GitHub token for equally short-lived AWS credentials, so there is no static
# key to leak, store in a repo secret, or rotate.

data "aws_iam_openid_connect_provider" "github" {
  count = var.enable_github_actions_role ? 1 : 0
  url   = "https://token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "github_actions_trust" {
  count = var.enable_github_actions_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github[0].arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # The golden role trusts only the exact main ref in explicitly-owned repos.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [for repo in var.github_actions_main_repos : "repo:${repo}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "github_actions" {
  count = var.enable_github_actions_role ? 1 : 0

  name               = "otterworks-github-actions"
  description        = "GitHub Actions CD: push service images and drive dashboard redeploys"
  assume_role_policy = data.aws_iam_policy_document.github_actions_trust[0].json

  # A workflow run is minutes; anything longer is only useful to a stolen token.
  max_session_duration = 3600

  tags = {
    Purpose = "Continuous delivery for demo tenants"
  }
}

data "aws_iam_policy_document" "github_actions" {
  count = var.enable_github_actions_role ? 1 : 0

  # ECR authorization is account-wide by API design (GetAuthorizationToken takes
  # no resource), so the repository-level grants below are what actually scope
  # this role's push access.
  statement {
    sid       = "EcrAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrPushPull"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchDeleteImage",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.ecr_repo_prefix}/*"]
  }

  # The same grant the provisioner user holds: read the dashboard passcode, and
  # nothing else. Everything CD does to a tenant goes through the dashboard's
  # HTTPS API, authenticated with that passcode.
  statement {
    sid       = "ReadDashboardPasscode"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [aws_secretsmanager_secret.dashboard_passcode.arn]
  }

  statement {
    sid       = "DecryptDashboardPasscode"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.dashboard_passcode.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${var.aws_region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "github_actions" {
  count = var.enable_github_actions_role ? 1 : 0

  name   = "cd-access"
  role   = aws_iam_role.github_actions[0].id
  policy = data.aws_iam_policy_document.github_actions[0].json
}

data "aws_iam_policy_document" "github_actions_branch_trust" {
  count = var.enable_github_actions_role ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github[0].arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values = flatten([
        for repo, refs in var.github_actions_branch_repos :
        [for ref in refs : "repo:${repo}:ref:refs/heads/${ref}"]
      ])
    }
  }
}

resource "aws_iam_role" "github_actions_branch" {
  count = var.enable_github_actions_role ? 1 : 0

  name                 = "otterworks-github-actions-branch"
  description          = "GitHub Actions CD: push isolated branch images and request tenant redeploys"
  assume_role_policy   = data.aws_iam_policy_document.github_actions_branch_trust[0].json
  max_session_duration = 3600

  tags = {
    Purpose = "Continuous delivery for isolated branch tenants"
  }
}

data "aws_iam_policy_document" "github_actions_branch" {
  count = var.enable_github_actions_role ? 1 : 0

  statement {
    sid       = "EcrAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrGoldenPull"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = ["arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.ecr_repo_prefix}/*"]
  }

  statement {
    sid    = "EcrBranchPush"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchDeleteImage",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.branch_ecr_repo_prefix}/*"]
  }

  # ECR has no image-tag IAM condition key, so isolation is by repository
  # namespace. `otterworks-branch/x` does not match `otterworks/*`.
  statement {
    sid    = "DenyGoldenRepoWrites"
    effect = "Deny"
    actions = [
      "ecr:BatchDeleteImage",
      "ecr:CompleteLayerUpload",
      "ecr:DeleteLifecyclePolicy",
      "ecr:DeleteRepository",
      "ecr:DeleteRepositoryPolicy",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:PutImageScanningConfiguration",
      "ecr:PutImageTagMutability",
      "ecr:PutLifecyclePolicy",
      "ecr:ReplicateImage",
      "ecr:SetRepositoryPolicy",
      "ecr:TagResource",
      "ecr:UntagResource",
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/${var.ecr_repo_prefix}/*"]
  }

  statement {
    sid       = "DenyDashboardPasscode"
    effect    = "Deny"
    actions   = ["secretsmanager:*"]
    resources = [aws_secretsmanager_secret.dashboard_passcode.arn]
  }

  statement {
    sid       = "DenyDashboardPasscodeKey"
    effect    = "Deny"
    actions   = ["kms:*"]
    resources = [aws_kms_key.dashboard_passcode.arn]
  }
}

resource "aws_iam_role_policy" "github_actions_branch" {
  count = var.enable_github_actions_role ? 1 : 0

  name   = "cd-branch-access"
  role   = aws_iam_role.github_actions_branch[0].id
  policy = data.aws_iam_policy_document.github_actions_branch[0].json
}
