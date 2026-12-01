output "account_id" { value = local.account_id }
output "region" { value = var.region }
output "state_bucket" { value = aws_s3_bucket.state.bucket }
output "ci_role_arn" { value = aws_iam_role.ci.arn }
output "oidc_provider_arn" { value = local.oidc_arn }
output "ecr_repository_urls" { value = { for k, r in aws_ecr_repository.app : k => r.repository_url } }
