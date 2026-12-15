# The agent itself is the Strands Agents SDK app in app/streamlit/agent.py (see README,
# "Design Decisions"). It is not a native Bedrock Agent, so this module creates no
# aws_bedrockagent_agent. It creates the IAM role the agent runs as, and the settings
# the app reads from its environment.

locals {
  # Cross-Region inference profiles ("us.amazon.nova-lite-v1:0") wrap a base model ID.
  base_model_id = replace(var.bedrock_model_id, "/^(us|eu|apac|us-gov)\\./", "")

  # The agent starts approvals but never calls the remediation Lambda itself.
  # Step Functions does that after a human approves (README, "Read-only by default").
  invokable_tool_arns = [for name, arn in var.lambda_tool_arns : arn if name != "remediate"]
}

data "aws_iam_policy_document" "agent_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.aws_account_id}:root"]
    }
  }
}

resource "aws_iam_role" "agent" {
  name               = "northpay-${var.environment}-agent-runtime"
  description        = "Role for the CloudOps agent (Strands app). Assumed by principals in this account that are allowed to call sts:AssumeRole on it."
  assume_role_policy = data.aws_iam_policy_document.agent_assume.json
}

resource "aws_iam_role_policy" "agent" {
  name = "agent-runtime"
  role = aws_iam_role.agent.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "InvokeModel"
        Effect = "Allow"
        Action = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        Resource = [
          # A cross-Region profile can route to any Region in its geography, so the Region is a wildcard.
          "arn:aws:bedrock:*::foundation-model/${local.base_model_id}",
          "arn:aws:bedrock:${var.aws_region}:${var.aws_account_id}:inference-profile/${var.bedrock_model_id}"
        ]
      },
      {
        Sid      = "ApplyGuardrail"
        Effect   = "Allow"
        Action   = ["bedrock:ApplyGuardrail"]
        Resource = "arn:aws:bedrock:${var.aws_region}:${var.aws_account_id}:guardrail/${var.guardrail_id}"
      },
      {
        Sid      = "RetrieveRunbooks"
        Effect   = "Allow"
        Action   = ["bedrock:Retrieve"]
        Resource = "arn:aws:bedrock:${var.aws_region}:${var.aws_account_id}:knowledge-base/${var.knowledge_base_id}"
      },
      {
        Sid      = "InvokeReadOnlyTools"
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = local.invokable_tool_arns
      },
      {
        Sid      = "RequestApproval"
        Effect   = "Allow"
        Action   = ["states:StartExecution"]
        Resource = var.sfn_arn
      }
    ]
  })
}
