# Agent-only CI permissions. The evaluation suite invokes the agent, which calls Bedrock models,
# retrieves from the Knowledge Base, and applies the Guardrail. ReadOnlyAccess covers Get/List only.
resource "aws_iam_role_policy" "ci_bedrock_eval" {
  name = "bedrock-evaluation"
  role = aws_iam_role.ci.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "InvokeModels"
        Effect = "Allow"
        Action = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        Resource = [
          "arn:${data.aws_partition.current.partition}:bedrock:${var.region}::foundation-model/*",
          "arn:${data.aws_partition.current.partition}:bedrock:${var.region}:${local.account_id}:inference-profile/*",
        ]
      },
      {
        Sid      = "RetrieveFromKnowledgeBase"
        Effect   = "Allow"
        Action   = ["bedrock:Retrieve"]
        Resource = "arn:${data.aws_partition.current.partition}:bedrock:${var.region}:${local.account_id}:knowledge-base/*"
      },
      {
        Sid      = "ApplyGuardrail"
        Effect   = "Allow"
        Action   = ["bedrock:ApplyGuardrail"]
        Resource = "arn:${data.aws_partition.current.partition}:bedrock:${var.region}:${local.account_id}:guardrail/*"
      },
    ]
  })
}
