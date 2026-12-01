# Bootstrap stack: run once per AWS account with local state (it creates the remote-state bucket).
terraform {
  required_version = ">= 1.8"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.75"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}

# AWS Budgets is a global service whose API lives in us-east-1.
provider "aws" {
  alias  = "billing"
  region = "us-east-1"
}
