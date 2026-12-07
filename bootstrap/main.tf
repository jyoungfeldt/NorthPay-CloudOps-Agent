data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  state_bucket = "${var.project}-tfstate-${local.account_id}"
  oidc_host    = "token.actions.githubusercontent.com"
  oidc_arn     = "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:oidc-provider/${local.oidc_host}"
  # GitHub's sub claim carries the repo name; IAM matching is case-sensitive, so accept both forms.
  repo_variants = distinct([var.github_repo, lower(var.github_repo)])
  ci_subjects = flatten([for r in local.repo_variants : [
    "repo:${r}:ref:refs/heads/main",
    "repo:${r}:pull_request",
  ]])
}

# ── Remote state bucket ─────────────────────────────────────────────────────
resource "aws_s3_bucket" "state" {
  bucket        = local.state_bucket
  force_destroy = var.force_destroy_state
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration { noncurrent_days = 30 }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.state]
}

# ── GitHub OIDC provider (one per account) ──────────────────────────────────
resource "aws_iam_openid_connect_provider" "github" {
  count           = var.create_oidc_provider ? 1 : 0
  url             = "https://${local.oidc_host}"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

# ── CI role assumed by GitHub Actions ───────────────────────────────────────
resource "aws_iam_role" "ci" {
  name                 = "${var.project}-github-ci"
  description          = "GitHub Actions OIDC role for ${var.github_repo} (main branch and pull requests only)"
  max_session_duration = 3600
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.oidc_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = { "${local.oidc_host}:aud" = "sts.amazonaws.com" }
        StringLike   = { "${local.oidc_host}:sub" = local.ci_subjects }
      }
    }]
  })
  depends_on = [aws_iam_openid_connect_provider.github]
}

# Read-only access lets CI run `terraform plan`. CI never applies; apply runs from launch.sh.
resource "aws_iam_role_policy_attachment" "ci_readonly" {
  role       = aws_iam_role.ci.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "ci_state" {
  name = "terraform-state"
  role = aws_iam_role.ci.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "ListBucket", Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.state.arn },
      { Sid    = "ReadStateWriteLock", Effect = "Allow",
        Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      Resource = "${aws_s3_bucket.state.arn}/${var.state_key_prefix}/*" },
    ]
  })
}

resource "aws_iam_role_policy" "ci_ecr" {
  count = length(var.ecr_repositories) > 0 ? 1 : 0
  name  = "ecr-push"
  role  = aws_iam_role.ci.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "EcrLogin", Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" },
      { Sid = "EcrPush", Effect = "Allow",
        Action = ["ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"],
      Resource = [for r in aws_ecr_repository.app : r.arn] },
    ]
  })
}

resource "aws_iam_role_policy" "ci_extra" {
  count  = var.ci_extra_policy_json == "" ? 0 : 1
  name   = "project-extra"
  role   = aws_iam_role.ci.id
  policy = var.ci_extra_policy_json
}

# ── Container registry ──────────────────────────────────────────────────────
resource "aws_ecr_repository" "app" {
  for_each             = toset(var.ecr_repositories)
  name                 = each.value
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true # POC: teardown removes images. Production: false.
  image_scanning_configuration { scan_on_push = true }

  # AES256 is encryption at rest with an AWS-owned key: no charge. A customer-managed KMS key would add $1/month.
  encryption_configuration { encryption_type = "AES256" }
}

# ECR requires the "tagStatus = any" rule to have the highest priority number, so the untagged rule goes first.
resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = toset(var.ecr_repositories)
  repository = aws_ecr_repository.app[each.key].name
  policy = jsonencode({ rules = [
    {
      rulePriority = 1, description = "Expire untagged images after 7 days",
      selection    = { tagStatus = "untagged", countType = "sinceImagePushed", countUnit = "days", countNumber = 7 },
      action       = { type = "expire" }
    },
    {
      rulePriority = 2, description = "Keep the 10 most recent images",
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 10 },
      action       = { type = "expire" }
    }
  ] })
}

# ── Cost budget (one per account) ───────────────────────────────────────────
resource "aws_budgets_budget" "credit" {
  provider          = aws.billing
  count             = var.create_budget ? 1 : 0
  name              = "northpay-free-plan-credit"
  budget_type       = "COST"
  limit_amount      = tostring(var.budget_limit_usd)
  limit_unit        = "USD"
  time_unit         = "MONTHLY"
  time_period_start = var.budget_start

  # The period start only matters at creation; ignoring it stops a later launch from "changing" the budget.
  lifecycle {
    ignore_changes = [time_period_start]
  }

  # Real dollars: credits, refunds, and discounts are NOT excluded, so the budget tracks what is billed.
  # Unblended cost is the default metric; it is set explicitly for clarity.
  cost_types {
    include_credit             = true
    include_discount           = true
    include_refund             = true
    include_recurring          = true
    include_subscription       = true
    include_support            = true
    include_tax                = true
    include_upfront            = true
    include_other_subscription = true
    use_amortized              = false
    use_blended                = false
  }

  dynamic "notification" {
    for_each = toset([for t in var.budget_thresholds_percent : tostring(t)])
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = tonumber(notification.value)
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_email]
    }
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_email]
  }
}
