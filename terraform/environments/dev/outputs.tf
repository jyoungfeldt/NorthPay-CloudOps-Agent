output "bedrock_model_id" {
  description = "Model ID for the agent runtime (export as BEDROCK_MODEL_ID)."
  value       = var.bedrock_model_id
}
output "vector_store" { value = var.vector_store }
output "knowledge_base_id" { value = module.knowledge_base.knowledge_base_id }
