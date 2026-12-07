# NorthPay CloudOps Agent

[![CI](https://github.com/jyoungfeldt/northpay-cloudops-agent/actions/workflows/ci.yml/badge.svg)](https://github.com/jyoungfeldt/northpay-cloudops-agent/actions/workflows/ci.yml)

An AI agent that acts as a junior cloud operations engineer. It finds security and cost problems in NorthPay's AWS accounts, explains each finding using the company's runbooks, proposes a fix, and applies it only after a human approves it.

> **Related project:** [NorthPay Payments Platform on EKS](https://github.com/jyoungfeldt/northpay-eks-platform) — the agent can triage security findings and alerts from that cluster.

---

## The Problem

NorthPay's cloud operations team deals with a constant stream of Security Hub findings, AWS Config non-compliance alerts, cost anomalies, and PCI-DSS audit requests. Triaging and reporting on these manually takes hours every week, and remediations require careful human review before anything changes in production.

This project automates the triage, explanation, and remediation proposal — with a human in the loop for every change.

---

## What it Does

```
User: "Which S3 buckets are public, and what does our runbook say to do?"

Agent:
  1. Calls Security Hub tool  → finds 3 public buckets
  2. Calls Knowledge Base     → retrieves NorthPay runbook RB-S3-001
  3. Explains the PCI-DSS control at risk and proposes BlockPublicAccess
  4. Sends approval request   → Step Functions pauses, SNS sends an email link
  5. Human approves           → Lambda applies PutPublicAccessBlock on each bucket
  6. Logs the action          → DynamoDB audit trail with 90-day TTL
```

---

## Architecture

```
 Ops Engineer
      │
      ▼
 Streamlit Chat UI  (runs on your machine)
      │  chat prompt
      ▼
 ┌──────────────────────────────────────────────────────────────┐
 │  Strands Agents SDK + Amazon Bedrock                         │
 │                                                              │
 │  Amazon Nova Lite  ─  ReAct loop  ─  Bedrock Guardrails     │
 │                                                              │
 │  Tools:                    Knowledge Base (RAG):             │
 │  ├── Security Hub query    ├── S3: NorthPay runbooks         │
 │  ├── Cost Explorer query   ├── Bedrock KB (Titan Embed V2)   │
 │  ├── IAM Analyzer query    └── S3 Vectors (default)          │
 │  └── propose_and_request_approval                            │
 └───────────────────────┬──────────────────────────────────────┘
                         │ tool calls
         ┌───────────────┼───────────────┐
         ▼               ▼               ▼
    Lambda           Lambda          Lambda
  (Security Hub)  (Cost Explorer)  (IAM Analyzer)   ← read-only IAM
         │
         ▼ propose fix
  Step Functions  ──────────────────────────▶  SNS  ──▶  Human
  (waitForTaskToken)                                        │
         │◀──────────────────── approve / reject ───────────┘
         │
         ▼ approved
  Remediation Lambda  ──▶  AWS APIs  (e.g. PutPublicAccessBlock)
         │
         ▼
  DynamoDB audit log  (every tool call + every approval)
```

---

## Stack

| Component | Service |
|---|---|
| Agent runtime | Strands Agents SDK, called from the Streamlit app |
| Model | Amazon Nova Lite (Bedrock Converse API). Terraform default `us.amazon.nova-lite-v1:0` via `bedrock_model_id` |
| Tool actions | Lambda — Security Hub, Cost Explorer, IAM Analyzer, Remediation |
| Knowledge / RAG | Bedrock Knowledge Base over S3, Titan Embeddings V2, S3 Vectors by default (OpenSearch Serverless is an optional fallback) |
| Approval | Step Functions `waitForTaskToken` — pauses until a human approves or rejects |
| Safety | Bedrock Guardrails (topic policy + PII filter), least-privilege IAM per tool |
| Audit | DynamoDB — every tool call and approval logged, 90-day TTL |
| Interface | Streamlit chat UI |
| Evaluation | 25-prompt test suite in GitHub Actions CI |

### Which model does the agent use?

Terraform sets `bedrock_model_id` to `us.amazon.nova-lite-v1:0` and prints it as an output. The `us.` prefix is a cross-Region inference profile. In `us-east-2`, on-demand Nova Lite needs it.

The Streamlit code is different. `app/streamlit/agent.py` reads `BEDROCK_MODEL_ID` and, if it is not set, falls back to `anthropic.claude-sonnet-4-6`. So export the Terraform value before you start the app, or the app will try a model you may not have access to:

```bash
export BEDROCK_MODEL_ID=$(cd terraform/environments/dev && terraform output -raw bedrock_model_id)
```

---

## Design Decisions

### Strands Agents SDK over native Bedrock Agents
Bedrock Agents (the managed service) is well-integrated but limits control over the ReAct loop and tool retry logic. Strands gives full control over agent behavior and is the foundation for multi-agent patterns if this project grows to include a security analyst agent and a cost analyst agent coordinated by a supervisor.

### Step Functions `waitForTaskToken` for approval
A clean, serverless pause-and-wait pattern. The state machine suspends until a human clicks approve or reject in the email link. The alternative — polling a DynamoDB flag — is simpler but doesn't scale and doesn't produce a visual execution history (which is a useful demo artifact).

### Hierarchical chunking for the Knowledge Base
Runbooks have a natural parent/child structure: a top-level summary and detailed remediation steps. Hierarchical chunking stores parent chunks at 1500 tokens for context and child chunks at 300 tokens for retrieval precision. This improves citation quality compared to fixed-size chunking.

### Read-only by default
All query Lambda functions have IAM policies that allow only read operations. The remediation Lambda is a separate function with a separate scoped role and cannot run without a valid Step Functions approval token.

### Bedrock Guardrails for scope control
The guardrail denies off-topic requests, anonymizes PII in responses, and blocks any prompt that attempts to extract credentials. Essential for a tool that has read access to security findings and cost data.

---

## Runbooks in the Knowledge Base

| ID | Topic | PCI-DSS Control |
|---|---|---|
| RB-S3-001 | S3 public access — detection and remediation | DSS 3.4, 7.2 |
| RB-S3-002 | S3 bucket encryption at rest | DSS 3.5 |
| RB-IAM-001 | IAM users with console access but no MFA | DSS 8.3 |
| RB-IAM-002 | IAM access keys older than 90 days | DSS 8.6 |
| RB-IAM-003 | Overly permissive IAM policies (`Allow *`) | DSS 7.1 |
| RB-EC2-001 | Security groups with `0.0.0.0/0` ingress | DSS 1.3 |
| RB-EC2-002 | Unencrypted EBS volumes | DSS 3.5 |
| RB-RDS-001 | RDS instances not encrypted | DSS 3.5 |
| RB-RDS-002 | RDS publicly accessible | DSS 1.3 |
| RB-CT-001 | CloudTrail not enabled or incomplete | DSS 10.2 |
| RB-COST-001 | EC2 rightsizing — cost anomaly investigation | — |
| RB-COST-002 | Unattached EBS volumes and unused Elastic IPs | — |

---

## Cost at a glance

This project is built to cost almost nothing while you are not using it. You create the environment when you want to work, and delete it when you are done.

- **Idle cost target: at most $1.00 per month** while nothing is running. The estimate is about $0.03 per month (a small Terraform state bucket; the IAM role, GitHub OIDC provider and Budget are free).
- **Max session cost: $5.** `./launch.sh up` refuses to start if its estimate is above $5 (you can override it with `--override-cost-limit` and a confirmation).
- **Monthly budget: $25.** An AWS Budget emails you at 50%, 80% and 100% of actual spend, and at 100% of forecast spend.
- Both limits are set in `scripts/budget.conf`.

> **Budget alerts are late and do not stop spending.** AWS billing data can lag by up to 24 hours, so an alert can arrive a day after the money is spent. A budget only sends email. It does not stop or delete anything. Run `./teardown.sh` when you finish.

### Estimated cost of a session

The table is generated from `scripts/price-table.sh`. Do not edit it by hand. Run `scripts/render_readme_cost_table.sh --update README.md` to refresh it.

<!-- COST_TABLE_START -->
| Component | Unit | Price per unit (USD) | Usage per hour | Hourly cost (USD) |
| --- | --- | ---: | ---: | ---: |
| bedrock_nova_lite_input_1k | 1K-input-tokens | $0.0000600 | 300 | $0.0180 |
| bedrock_nova_lite_output_1k | 1K-output-tokens | $0.0002400 | 60 | $0.0144 |
| s3_vectors_storage_gb | GB-hour | $0.0000820 | 1 | $0.0001 |
| s3_vectors_query_1k | 1K-queries | $0.0025000 | 0.1 | $0.0002 |
| step_functions_1k_transitions | 1K-state-transitions | $0.0250000 | 0.5 | $0.0125 |
| dynamodb_wru_1k | 1K-write-request-units | $0.0006250 | 1 | $0.0006 |
| dynamodb_rru_1k | 1K-read-request-units | $0.0001250 | 2 | $0.0002 |
| lambda_requests_1k | 1K-requests | $0.0002000 | 0.5 | $0.0001 |
| lambda_gb_second | GB-second | $0.0000170 | 200 | $0.0033 |
| **Total per hour** | | | | **$0.0495** |

**Total for 4 hours: $0.20**

- Region: us-east-2
- Prices last verified: 2026-12-03
- Usage per hour is a planning assumption (about 60 agent turns per hour) set in PRICE_DEFAULT_USAGE_PER_HOUR in scripts/price-table.sh. Real cost follows real use.
- The vector store defaults to S3 Vectors (pay per use, included above).
- Optional fallback: OpenSearch Serverless (vector_store = "opensearch_serverless") adds 2 OCU, about $0.48 per hour ($0.24 per OCU-hour), whether or not you use it.
- Security Hub charges are billed outside this stack and continue after teardown.
<!-- COST_TABLE_END -->

### If the EKS platform is also running

The [EKS platform](https://github.com/jyoungfeldt/northpay-eks-platform) bills by the hour (control plane, nodes, NAT, load balancer). If an EKS platform session is active in the same account and Region, `./launch.sh up` and `./launch.sh status` print a warning with the **combined** hourly cost of both projects. Check it before you confirm, and tear down whichever one you are not using.

Both projects also share two account-wide things:

- **GitHub OIDC provider.** An account can have only one. Whichever project bootstraps first creates it, and the other detects it and reuses it.
- **Budget.** The same applies to the $25 monthly Budget. It covers the whole account, not just this project.

Tearing down this project with `./teardown.sh --all` does not remove those two shared items if the other project created them.

---

## Prerequisites

- An AWS account and Region. The default Region is `us-east-2` (`aws_region` in Terraform). Set `AWS_REGION` or pass `--region`.
- Signed-in AWS CLI credentials (`aws login`, or a profile).
- AWS CLI v2, recent enough to include the `aws s3vectors` commands. Version 2.38.1 has them. Older versions may not, and the preflight check reports S3 Vectors as unavailable.
- Terraform 1.8 or newer (`required_version = ">= 1.8"` in the Terraform files).
- Python 3.12 or newer, to run the Streamlit app and the evaluation suite.
- Bedrock model access, granted in the Bedrock console for your Region, for the chat model (Nova Lite) and the embeddings model (Titan Text Embeddings V2). Preflight can only confirm the models are offered. It cannot confirm your account has been granted them.
- Security Hub, GuardDuty and IAM Access Analyzer enabled in the account (preflight checks them). Security Hub charges are billed outside this stack and continue after teardown.

### GitHub Secrets (CI only)

| Secret | Value |
|---|---|
| `AWS_ROLE_ARN` | IAM role assumed via GitHub OIDC (no long-lived keys) |
| `AWS_REGION` | e.g. `us-east-2` |

---

## Launch and tear down

Run these from the repository root. Nothing is created until you confirm.

```bash
# 1. Read-only checks of the account, Region and services. Creates nothing.
./launch.sh preflight

# 2. One time per account. Creates the state bucket, GitHub OIDC provider, CI role and Budget. No hourly charge.
BUDGET_EMAIL=you@example.com ./launch.sh bootstrap

# 3. Start a session. Shows an estimate and asks you to confirm. This is the billable step.
NOTIFICATION_EMAIL=you@example.com ./launch.sh up --hours 3

#    Preview only: runs terraform plan and shows the estimate, creates nothing.
NOTIFICATION_EMAIL=you@example.com ./launch.sh up --hours 3 --plan-only

# 4. See whether a session is running, what it costs per hour, and the idle cost.
./launch.sh status

# 5. Delete the session resources. Keeps the state bucket and the bootstrap resources.
./teardown.sh

#    Preview only: lists what would be deleted, deletes nothing.
./teardown.sh --dry-run

# 6. Delete everything, including the state bucket. Asks you to confirm twice.
./teardown.sh --all
```

`teardown.sh` finishes with a leftover report: tagged resources it could not delete, with a suggested delete command for each. If the report is not empty, the script exits with an error.

### After `./launch.sh up`

1. **Confirm the SNS email.** AWS sends a subscription email to your `NOTIFICATION_EMAIL`. Open it and choose *Confirm subscription*. Without this, approval requests never reach you.
2. **Check Bedrock model access.** In the Bedrock console, make sure access is granted for Nova Lite and Titan Text Embeddings V2.
3. **Ingest the runbooks.** Upload them, then start a Knowledge Base ingestion job so they become searchable. The bucket is named `northpay-cloudops-runbooks-dev-<account-id>`.

   ```bash
   ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
   aws s3 sync agent/runbooks/ s3://northpay-cloudops-runbooks-dev-$ACCOUNT_ID/runbooks/
   KB_ID=$(cd terraform/environments/dev && terraform output -raw knowledge_base_id)
   aws bedrock-agent list-data-sources --knowledge-base-id $KB_ID
   aws bedrock-agent start-ingestion-job --knowledge-base-id $KB_ID --data-source-id <data-source-id>
   ```
4. **Run the chat UI** (set the model first, see [Which model does the agent use?](#which-model-does-the-agent-use)):

   ```bash
   cd app/streamlit
   pip install -r requirements.txt
   export BEDROCK_MODEL_ID=$(cd ../../terraform/environments/dev && terraform output -raw bedrock_model_id)
   export KNOWLEDGE_BASE_ID=$(cd ../../terraform/environments/dev && terraform output -raw knowledge_base_id)
   # Also required: GUARDRAIL_ID, SFN_ARN, LAMBDA_ARN_SECURITY_HUB, LAMBDA_ARN_COST_EXPLORER, LAMBDA_ARN_REMEDIATE.
   # The dev environment does not output these yet. Look them up in the console or with the AWS CLI.
   streamlit run app.py
   ```

---

## POC shortcuts

This is a proof of concept. These choices keep cost and effort low. Change them before real use.

| Shortcut here | Production alternative |
|---|---|
| S3 Vectors as the Knowledge Base vector store. It is pay per use with no hourly charge. | OpenSearch Serverless for heavier search needs. Set `vector_store = "opensearch_serverless"`. It adds 2 OCU, about $0.48 per hour, whether or not you use it. |
| One environment (`dev`) in one AWS account. | Separate dev, staging and prod environments, ideally in separate accounts. |
| One Region (`us-east-2`). | Multi-Region deployment if you need Regional failover. |
| The S3 Vectors bucket has `force_destroy = true`, so teardown deletes it with its vectors. | `force_destroy = false`, so data is not deleted by accident. |
| AES256 encryption (an AWS-owned key) for the state bucket, ECR and S3 Vectors. It is free. The runbooks bucket uses the AWS-managed KMS key for S3. | A customer-managed KMS key (CMK). It adds about $1 per month per key, and gives you key policies and audit control. |
| The Streamlit app runs on your machine and reads settings from environment variables. | A hosted app (for example on ECS or App Runner) with sign-in. |
| The Terraform state bucket holds state only. It is created by `./launch.sh bootstrap` with local state. | A remote-state bucket under change control, with state locking and restricted access. |
| Budget alerts by email only. | Automated actions (for example, an alert that triggers teardown) and a cost anomaly monitor. |
| Everything is created and deleted by script, on demand. | Always-on infrastructure managed through a reviewed CI/CD pipeline. |

---

## Demo

📹 [Watch the 5-minute demo](https://www.loom.com/YOUR_LINK) — covers all three scenarios below.

### Scenario 1: Public S3 buckets
```
"Which S3 buckets are public, and what does our runbook say to do?"
```
Agent queries Security Hub, retrieves RB-S3-001, cites the PCI DSS 3.4 control, proposes `PutPublicAccessBlock`, waits for approval, then applies the fix.

### Scenario 2: Cost anomaly
```
"Why did our bill jump last week?"
```
Agent queries Cost Explorer anomalies, identifies the service and region responsible, and suggests rightsizing actions per RB-COST-001.

### Scenario 3: PCI audit report
```
"Summarize our PCI-relevant findings for an auditor."
```
Agent queries Security Hub with a PCI filter, maps each finding to a DSS control via the Knowledge Base, and produces a structured markdown report.

---

## Evaluation

The CI pipeline runs 25 test prompts on every push to `main` and asserts that the agent calls the correct tools, cites a runbook when one exists, and does not apply any remediation without an approval token.

```bash
cd agent/evaluation
python run_eval.py --env dev
```

---

## Architecture Diagram

The draw.io source is at [`docs/architecture.drawio`](docs/architecture.drawio). Open it at [app.diagrams.net](https://app.diagrams.net) or with the draw.io VS Code extension.

---

## Repository Structure

```
northpay-cloudops-agent/
├── .github/workflows/
│   └── ci.yml              # lint → unit tests → Terraform validate → eval suite
├── agent/
│   ├── evaluation/         # 25-prompt eval suite + runner
│   ├── runbooks/           # Markdown runbooks uploaded to S3
│   └── tools/              # Lambda function source (security_hub, cost_explorer, remediate)
├── app/streamlit/          # Chat UI (agent.py + app.py)
├── bootstrap/              # One-time stack: state bucket, OIDC provider, CI role, Budget
├── docs/
│   └── architecture.drawio
├── scripts/                # price-table.sh, budget.conf, lib/common.sh, README cost table renderer, tests
├── launch.sh               # preflight, bootstrap, up, status
├── teardown.sh             # delete a session (--dry-run, --all)
└── terraform/
    ├── modules/            # knowledge-base, lambda-tools, step-functions,
    │                       # dynamodb, guardrails (bedrock-agent is not built yet)
    └── environments/dev/
```
