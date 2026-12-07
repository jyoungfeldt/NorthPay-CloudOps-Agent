variable "environment" { type = string }
variable "aws_account_id" { type = string }
variable "aws_region" { type = string }
variable "vector_store" {
  description = "Vector store backing the knowledge base: s3_vectors (no hourly cost) or opensearch_serverless (about 2 OCUs always on)."
  type        = string
  default     = "s3_vectors"
  validation {
    condition     = contains(["s3_vectors", "opensearch_serverless"], var.vector_store)
    error_message = "vector_store must be \"s3_vectors\" or \"opensearch_serverless\"."
  }
}
