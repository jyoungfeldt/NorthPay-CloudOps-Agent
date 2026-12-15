output "agent_role_arn" { value = aws_iam_role.agent.arn }

# Environment variables app/streamlit/agent.py reads. None of these are secrets.
output "agent_env" {
  value = {
    BEDROCK_MODEL_ID         = var.bedrock_model_id
    KNOWLEDGE_BASE_ID        = var.knowledge_base_id
    GUARDRAIL_ID             = var.guardrail_id
    GUARDRAIL_VERSION        = var.guardrail_version
    SFN_ARN                  = var.sfn_arn
    LAMBDA_ARN_SECURITY_HUB  = var.lambda_tool_arns["security_hub"]
    LAMBDA_ARN_COST_EXPLORER = var.lambda_tool_arns["cost_explorer"]
    LAMBDA_ARN_REMEDIATE     = var.lambda_tool_arns["remediate"]
  }
}
