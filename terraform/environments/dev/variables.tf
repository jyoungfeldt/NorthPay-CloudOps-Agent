variable "aws_region" {
  type    = string
  default = "us-east-2"
}

variable "environment" {
  type    = string
  default = "dev"
}

variable "notification_email" {
  description = "Email address to receive approval notifications"
  type        = string
}
variable "vector_store" {
  description = "Knowledge base vector store: s3_vectors (default, no hourly cost) or opensearch_serverless (about 2 OCUs always on)."
  type        = string
  default     = "s3_vectors"
  validation {
    condition     = contains(["s3_vectors", "opensearch_serverless"], var.vector_store)
    error_message = "vector_store must be \"s3_vectors\" or \"opensearch_serverless\"."
  }
}
variable "bedrock_model_id" {
  description = "Bedrock model or inference profile ID the agent invokes. In us-east-2, on-demand Nova Lite needs the US cross-Region inference profile."
  type        = string
  default     = "us.amazon.nova-lite-v1:0"
}
