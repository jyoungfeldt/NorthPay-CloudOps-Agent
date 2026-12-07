variable "region" {
  description = "Selected Region for all regional resources."
  type        = string
  default     = "us-east-2"
}

variable "project" {
  description = "Short project name used in resource names (e.g. northpay-eks)."
  type        = string
}

variable "github_repo" {
  description = "Exact GitHub owner/repo (case-sensitive), e.g. jyoungfeldt/Northpay-EKS-Platform."
  type        = string
}

variable "state_key_prefix" {
  description = "State object prefix the CI role may read and lock (e.g. eks-platform)."
  type        = string
}

variable "ecr_repositories" {
  description = "ECR repositories to create. CI may push to these only."
  type        = list(string)
  default     = []
}

variable "ci_extra_policy_json" {
  description = "Optional extra inline policy for the CI role (JSON). Empty for none."
  type        = string
  default     = ""
}

variable "create_oidc_provider" {
  description = "Create the account-wide GitHub OIDC provider. launch.sh sets false when it already exists."
  type        = bool
  default     = true
}

variable "create_budget" {
  description = "Create the account-wide cost budget. launch.sh sets false when it already exists."
  type        = bool
  default     = true
}

variable "budget_limit_usd" {
  description = "Monthly budget limit in USD. launch.sh passes the value from scripts/budget.conf."
  type        = number
  default     = 25

  validation {
    condition     = var.budget_limit_usd > 0
    error_message = "budget_limit_usd must be greater than 0."
  }
}

variable "budget_thresholds_percent" {
  description = "Percentages of the monthly limit that trigger an email on ACTUAL cost. One extra FORECASTED alert at 100 percent is always created."
  type        = list(number)
  default     = [50, 80, 100]
}

variable "budget_start" {
  description = "First day of the budget period (YYYY-MM-01_00:00). Only used when the budget is created."
  type        = string
  default     = "2026-11-01_00:00"
}

variable "force_destroy_state" {
  description = "Allow destroying the state bucket while it still holds objects. teardown.sh --all sets this; keep false otherwise."
  type        = bool
  default     = false
}

variable "budget_email" {
  description = "Email address that receives budget alerts. Required, no default."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_email))
    error_message = "budget_email must be a non-empty, valid email address (for example you@example.com)."
  }
}
