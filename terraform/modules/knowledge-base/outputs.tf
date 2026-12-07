output "knowledge_base_id" { value = aws_bedrockagent_knowledge_base.runbooks.id }
output "runbooks_bucket_name" { value = aws_s3_bucket.runbooks.bucket }
output "data_source_id" { value = aws_bedrockagent_data_source.runbooks.data_source_id }
output "vector_store" { value = var.vector_store }
output "vector_bucket_name" { value = one(aws_s3vectors_vector_bucket.kb[*].vector_bucket_name) }
output "vector_index_arn" { value = one(aws_s3vectors_index.kb[*].index_arn) }
output "opensearch_collection_arn" { value = one(aws_opensearchserverless_collection.kb[*].arn) }
