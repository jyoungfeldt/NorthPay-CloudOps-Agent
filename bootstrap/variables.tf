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
  description = "Budget limit in USD (the free-plan credit)."
  type        = number
  default     = 100
}

variable "budget_thresholds_usd" {
  description = "Absolute spend thresholds that trigger an email alert."
  type        = list(number)
  default     = [50, 75, 90]
}

variable "budget_email" {
  description = "Email address that receives budget alerts."
  type        = string
  default     = ""

  validation {
    condition     = !var.create_budget || can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_email))
    error_message = "budget_email must be a valid address when create_budget is true."
  }
}
