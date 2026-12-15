variable "environment" { type = string }
variable "aws_account_id" { type = string }
variable "aws_region" { type = string }

variable "bedrock_model_id" {
  description = "Bedrock model or inference profile ID the agent invokes (for example us.amazon.nova-lite-v1:0)."
  type        = string
}

variable "knowledge_base_id" { type = string }
variable "guardrail_id" { type = string }
variable "guardrail_version" { type = string }

variable "lambda_tool_arns" {
  description = "Map of tool name to Lambda ARN (security_hub, cost_explorer, remediate). The agent may invoke only the read-only tools."
  type        = map(string)
}

variable "sfn_arn" {
  description = "Approval state machine ARN. The agent may only start executions."
  type        = string
}
