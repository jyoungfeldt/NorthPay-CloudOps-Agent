output "bedrock_model_id" {
  description = "Model ID for the agent runtime (export as BEDROCK_MODEL_ID)."
  value       = var.bedrock_model_id
}
output "vector_store" { value = var.vector_store }
output "knowledge_base_id" { value = module.knowledge_base.knowledge_base_id }
output "agent_role_arn" { value = module.bedrock_agent.agent_role_arn }
output "agent_env" { value = module.bedrock_agent.agent_env }

# Shell lines for the Streamlit app. Run: eval "$(terraform output -raw agent_env_exports)"
output "agent_env_exports" {
  value = join("\n", [for k, v in module.bedrock_agent.agent_env : "export ${k}='${v}'"])
}
