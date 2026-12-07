# ── S3 bucket for runbooks ────────────────────────────────────────────────────

resource "aws_s3_bucket" "runbooks" {
  bucket = "northpay-cloudops-runbooks-${var.environment}-${var.aws_account_id}"
}

resource "aws_s3_bucket_versioning" "runbooks" {
  bucket = aws_s3_bucket.runbooks.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "runbooks" {
  bucket = aws_s3_bucket.runbooks.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "runbooks" {
  bucket                  = aws_s3_bucket.runbooks.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ── Bedrock Knowledge Base IAM role ──────────────────────────────────────────

resource "aws_iam_role" "kb" {
  name = "northpay-${var.environment}-bedrock-kb"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "bedrock.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = var.aws_account_id
        }
      }
    }]
  })
}

locals {
  use_s3_vectors = var.vector_store == "s3_vectors"
  use_aoss       = var.vector_store == "opensearch_serverless"
  vector_index   = "northpay-runbooks"

  # Least privilege: only the statement for the selected vector store is attached,
  # scoped to that store's single index or collection.
  vector_store_statements = concat(
    [for idx in aws_s3vectors_index.kb : {
      Sid    = "S3VectorsIndexAccess"
      Effect = "Allow"
      Action = [
        "s3vectors:GetIndex",
        "s3vectors:QueryVectors",
        "s3vectors:PutVectors",
        "s3vectors:GetVectors",
        "s3vectors:DeleteVectors"
      ]
      Resource = idx.index_arn
    }],
    [for c in aws_opensearchserverless_collection.kb : {
      Sid      = "OpenSearchServerlessAccess"
      Effect   = "Allow"
      Action   = ["aoss:APIAccessAll"]
      Resource = c.arn
    }]
  )
}

resource "aws_iam_role_policy" "kb" {
  role = aws_iam_role.kb.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid    = "S3RunbookAccess"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:ListBucket"]
        Resource = [
          aws_s3_bucket.runbooks.arn,
          "${aws_s3_bucket.runbooks.arn}/*"
        ]
      },
      {
        Sid      = "BedrockEmbeddingModel"
        Effect   = "Allow"
        Action   = ["bedrock:InvokeModel"]
        Resource = "arn:aws:bedrock:${var.aws_region}::foundation-model/amazon.titan-embed-text-v2:0"
      }
    ], local.vector_store_statements)
  })
}

# ── S3 Vectors store (default): no hourly charge, pay per storage and query ──
resource "aws_s3vectors_vector_bucket" "kb" {
  count = local.use_s3_vectors ? 1 : 0

  vector_bucket_name = "northpay-kb-vectors-${var.environment}-${var.aws_account_id}"
  force_destroy      = true # on-demand environments are torn down with their vectors

  encryption_configuration {
    sse_type = "AES256"
  }
}

resource "aws_s3vectors_index" "kb" {
  count = local.use_s3_vectors ? 1 : 0

  index_name         = local.vector_index
  vector_bucket_name = aws_s3vectors_vector_bucket.kb[0].vector_bucket_name
  data_type          = "float32"
  dimension          = 1024 # Titan Text Embeddings V2 default
  distance_metric    = "cosine"

  # Bedrock stores chunk text and metadata as vector metadata. They must be
  # non-filterable or they exceed the filterable metadata size limit.
  metadata_configuration {
    non_filterable_metadata_keys = ["AMAZON_BEDROCK_TEXT", "AMAZON_BEDROCK_METADATA"]
  }

  encryption_configuration {
    sse_type = "AES256"
  }
}

# ── OpenSearch Serverless collection (vector store) ───────────────────────────

resource "aws_opensearchserverless_security_policy" "kb_encryption" {
  count = local.use_aoss ? 1 : 0
  name  = "northpay-kb-${var.environment}"
  type  = "encryption"
  policy = jsonencode({
    Rules = [{
      ResourceType = "collection"
      Resource     = ["collection/northpay-kb-${var.environment}"]
    }]
    AWSOwnedKey = true
  })
}

resource "aws_opensearchserverless_security_policy" "kb_network" {
  count = local.use_aoss ? 1 : 0
  name  = "northpay-kb-${var.environment}"
  type  = "network"
  # AllowFromPublic must be the literal value true (not a variable or expression).
  # Authentication and authorisation are enforced by the data access policy and
  # IAM — public network access does not mean unauthenticated access.
  policy = jsonencode([{
    Rules = [
      { ResourceType = "collection", Resource = ["collection/northpay-kb-${var.environment}"] },
      { ResourceType = "dashboard", Resource = ["collection/northpay-kb-${var.environment}"] }
    ]
    AllowFromPublic = true
  }])
}

resource "aws_opensearchserverless_access_policy" "kb" {
  count = local.use_aoss ? 1 : 0
  name  = "northpay-kb-${var.environment}"
  type  = "data"
  policy = jsonencode([
    {
      # KB IAM role: full index access for ingestion and retrieval
      Rules = [
        {
          ResourceType = "collection"
          Resource     = ["collection/northpay-kb-${var.environment}"]
          Permission = ["aoss:CreateCollectionItems", "aoss:DeleteCollectionItems",
          "aoss:UpdateCollectionItems", "aoss:DescribeCollectionItems"]
        },
        {
          ResourceType = "index"
          Resource     = ["index/northpay-kb-${var.environment}/*"]
          Permission = ["aoss:CreateIndex", "aoss:DeleteIndex", "aoss:UpdateIndex",
          "aoss:DescribeIndex", "aoss:ReadDocument", "aoss:WriteDocument"]
        }
      ]
      Principal = [aws_iam_role.kb.arn]
    },
    {
      # Caller identity: index access so Bedrock can create the vector index
      Rules = [
        {
          ResourceType = "index"
          Resource     = ["index/northpay-kb-${var.environment}/*"]
          Permission = ["aoss:CreateIndex", "aoss:DescribeIndex",
          "aoss:ReadDocument", "aoss:WriteDocument"]
        }
      ]
      Principal = ["arn:aws:iam::${var.aws_account_id}:root"]
    }
  ])
}

resource "aws_opensearchserverless_collection" "kb" {
  count = local.use_aoss ? 1 : 0
  name  = "northpay-kb-${var.environment}"
  type  = "VECTORSEARCH"

  depends_on = [
    aws_opensearchserverless_security_policy.kb_encryption[0],
    aws_opensearchserverless_security_policy.kb_network[0],
    aws_opensearchserverless_access_policy.kb[0]
  ]
}

# ── Create vector index in OpenSearch Serverless ─────────────────────────────
# Bedrock Knowledge Base requires the index to exist before it can register
# the collection as a storage backend. The index must have exact field names
# and a knn_vector mapping for the embedding dimension (1024 for Titan Embed V2).

resource "null_resource" "create_vector_index" {
  count = local.use_aoss ? 1 : 0
  triggers = {
    collection_arn = aws_opensearchserverless_collection.kb[0].arn
  }

  provisioner "local-exec" {
    interpreter = ["python3", "-c"]
    command     = <<-PYTHON
import boto3, json, requests, sys, time
from requests_aws4auth import AWS4Auth

aoss   = boto3.client('opensearchserverless', region_name='${var.aws_region}')
detail = aoss.batch_get_collection(names=['northpay-kb-${var.environment}'])
endpoint = detail['collectionDetails'][0]['collectionEndpoint']

creds = boto3.Session().get_credentials().get_frozen_credentials()
auth  = AWS4Auth(creds.access_key, creds.secret_key,
                 '${var.aws_region}', 'aoss', session_token=creds.token)

# Wait up to 60s for the collection to be fully ready
for _ in range(12):
    r = requests.get(f"{endpoint}/_cat/indices", auth=auth)
    if r.status_code != 403:
        break
    time.sleep(5)

# Check if index exists
r = requests.get(f"{endpoint}/northpay-runbooks", auth=auth)
if r.status_code == 200:
    print("Index already exists")
    sys.exit(0)

index_body = {
    "settings": {"index.knn": True},
    "mappings": {
        "properties": {
            "embedding": {
                "type": "knn_vector", "dimension": 1024,
                "method": {"name": "hnsw", "space_type": "l2",
                           "engine": "faiss",
                           "parameters": {"ef_construction": 512, "m": 16}}
            },
            "text":     {"type": "text"},
            "metadata": {"type": "text"}
        }
    }
}
r2 = requests.put(f"{endpoint}/northpay-runbooks", auth=auth,
                  json=index_body, headers={"Content-Type": "application/json"})
if r2.status_code not in (200, 201):
    print(f"ERROR: {r2.status_code} {r2.text}", file=sys.stderr)
    sys.exit(1)
print(f"Created index northpay-runbooks: {r2.status_code}")
PYTHON
  }

  depends_on = [
    aws_opensearchserverless_collection.kb[0],
    aws_iam_role_policy.kb,
    aws_opensearchserverless_access_policy.kb[0],
  ]
}

# ── Bedrock Knowledge Base ────────────────────────────────────────────────────

resource "aws_bedrockagent_knowledge_base" "runbooks" {
  name     = "northpay-runbooks-${var.environment}"
  role_arn = aws_iam_role.kb.arn

  knowledge_base_configuration {
    type = "VECTOR"
    vector_knowledge_base_configuration {
      embedding_model_arn = "arn:aws:bedrock:${var.aws_region}::foundation-model/amazon.titan-embed-text-v2:0"
    }
  }

  storage_configuration {
    type = local.use_s3_vectors ? "S3_VECTORS" : "OPENSEARCH_SERVERLESS"

    dynamic "s3_vectors_configuration" {
      for_each = aws_s3vectors_index.kb
      content {
        index_arn = s3_vectors_configuration.value.index_arn
      }
    }

    dynamic "opensearch_serverless_configuration" {
      for_each = aws_opensearchserverless_collection.kb
      content {
        collection_arn    = opensearch_serverless_configuration.value.arn
        vector_index_name = local.vector_index
        field_mapping {
          vector_field   = "embedding"
          text_field     = "text"
          metadata_field = "metadata"
        }
      }
    }
  }

  depends_on = [
    aws_iam_role_policy.kb,
    null_resource.create_vector_index,
  ]
}

resource "aws_bedrockagent_data_source" "runbooks" {
  knowledge_base_id = aws_bedrockagent_knowledge_base.runbooks.id
  name              = "northpay-runbooks-s3"

  data_source_configuration {
    type = "S3"
    s3_configuration {
      bucket_arn = aws_s3_bucket.runbooks.arn
    }
  }

  vector_ingestion_configuration {
    chunking_configuration {
      chunking_strategy = "HIERARCHICAL"
      hierarchical_chunking_configuration {
        level_configuration {
          max_tokens = 1500 # parent chunk
        }
        level_configuration {
          max_tokens = 300 # child chunk for retrieval
        }
        overlap_tokens = 60
      }
    }
  }
}

# Existing deployments created these resources before they became conditional.
# `moved` keeps them in state at their new [0] address instead of destroy/create.
moved {
  from = aws_opensearchserverless_security_policy.kb_encryption
  to   = aws_opensearchserverless_security_policy.kb_encryption[0]
}
moved {
  from = aws_opensearchserverless_security_policy.kb_network
  to   = aws_opensearchserverless_security_policy.kb_network[0]
}
moved {
  from = aws_opensearchserverless_access_policy.kb
  to   = aws_opensearchserverless_access_policy.kb[0]
}
moved {
  from = aws_opensearchserverless_collection.kb
  to   = aws_opensearchserverless_collection.kb[0]
}
moved {
  from = null_resource.create_vector_index
  to   = null_resource.create_vector_index[0]
}
