# AWS first deploy notes

A checklist for the first time this project runs in a real AWS account.

Nothing here has been run. No AWS account, `terraform`, `tflint` or `kubectl` was available when this was written. Every item comes from reading the repo. Lines marked **(guess)** are my inference, not something I could check.

## 1. Before you start

- [ ] Use a sandbox account you can delete. `launch.sh` asks you to confirm the account before it changes anything, and warns if the account differs from the last logged run.
- [ ] Install: AWS CLI v2 (2.38.1 has `aws s3vectors`, older versions may not), Terraform 1.8 or newer, Python 3.12 or newer, `git`. The OpenSearch fallback also runs a local Python script with `boto3` (`null_resource.create_vector_index` in `terraform/modules/knowledge-base/main.tf`).
- [ ] Sign in to the AWS CLI (`aws login` or a profile). Set `AWS_REGION=us-east-2` or pass `--region`.
- [ ] Run `./launch.sh preflight`. It is read-only.

## 2. Known blockers

| Blocker | What the repo says | What to do |
|---|---|---|
| Bedrock model access (us-east-2) | Preflight can only confirm a model is *offered*. It cannot confirm your account was *granted* it (`np_chk_bedrock`, README Prerequisites). Needed: Nova Lite (`us.amazon.nova-lite-v1:0`) and Titan Text Embeddings V2 (`amazon.titan-embed-text-v2:0`). | Open the Bedrock console in us-east-2, Model access, request both. Do this before `up`. **(guess)** Some accounts need the grant to finish before the first call works. |
| Cross-Region inference profile | The `us.` prefix routes to other US Regions. The agent role in `terraform/modules/bedrock-agent/main.tf` allows the base model in any Region for this reason. The CI role (`bootstrap/agent_ci.tf`) allows `foundation-model/*` only in `var.region`. | If the CI evaluation fails with AccessDenied on the model, widen the CI role the same way. **(guess)** |
| Service quotas | Preflight checks no quotas for this project. Its EKS quota checks were removed. | **(guess)** New accounts can have low Lambda concurrency and Bedrock token-per-minute limits. Check Service Quotas for Bedrock Nova Lite in us-east-2 if you see throttling. |
| S3 Vectors availability | Optional preflight check. If it fails, `launch.sh` sets `vector_store = "opensearch_serverless"` in `launch.auto.tfvars` and the estimate adds 2 OCU (about $0.48/hour). | Read the WARNING lines in the preflight output. Prefer upgrading the AWS CLI over accepting the fallback. |
| Terraform AWS provider | `~> 6.27` is needed for S3 Vectors in Knowledge Bases (comment in `environments/dev/main.tf`). `.terraform.lock.hcl` is gitignored, so each machine picks its own 6.x version. | If `terraform init` picks an older version, run `terraform init -upgrade`. |
| Security Hub, GuardDuty, IAM Access Analyzer | Security Hub is a required preflight check. The other two are optional. Security Hub charges continue after teardown. | Enable Security Hub (and its standards) first. A new account has no findings, so the agent has nothing to report. **(guess)** Enable a standard and wait for findings. |
| GitHub OIDC | One provider per account. Bootstrap detects an existing one and reuses it. The CI role trusts only `repo:<owner>/<repo>:ref:refs/heads/main` and `:pull_request`. The repo name is read from `git remote get-url origin`. | The `origin` remote must be a github.com URL, or bootstrap stops. The CI badge in the README points at `jyoungfeldt/northpay-cloudops-agent`; make sure the remote matches the repo that runs CI. |
| State bucket order | Bootstrap creates the bucket (`northpay-agent-tfstate-<account>`) with local state, then writes `terraform/environments/dev/backend.hcl`. `up` stops if `backend.hcl` is missing. | Always run `bootstrap` before `up`. Keep `bootstrap/terraform.tfstate` (local, gitignored); losing it makes the next bootstrap fail with "already exists". |
| SNS email confirmation | Step Functions publishes to an SNS topic with an email subscription. It stays `PendingConfirmation` until you click the link. | Confirm the email right after `up`. See gap 1 in section 7: even confirmed, the approval email carries a raw task token, not a link. |
| Budget alerts | $25 monthly budget, alerts at 50%, 80%, 100% actual and 100% forecast. Billing data can lag up to 24 hours. A budget only emails. | Confirm the budget email too. Run `./teardown.sh` when done. |

## 3. The cost gate in `launch.sh`

- `scripts/budget.conf` sets `MAX_SESSION_COST_USD=5` and `MONTHLY_BUDGET_LIMIT_USD=25`.
- `up` builds an estimate from `scripts/price-table.sh` for `--hours N` and calls `np_cost_gate`. If the estimate is above the limit it refuses and exits non-zero. Nothing is changed.
- `--override-cost-limit` lets it continue, but only after a typed confirmation.
- Then there is a second confirmation: "Launch the Environment_Stack ... (billable ...)". `--yes` answers these prompts for you. Do not use `--yes` on the first run.
- `--hours` above 8 (`SESSION_WARN_HOURS`) prints a warning.
- The estimate covers about 60 agent turns per hour. Real cost follows real use. Security Hub is not included.
- `up --plan-only` runs `terraform plan` and applies nothing. Start there.

## 4. Ordered commands (from the README)

Run from the repo root.

```bash
# 1. Read-only checks. Creates nothing.
./launch.sh preflight

# 2. One time per account. State bucket, OIDC provider, CI role, Budget. No hourly charge.
BUDGET_EMAIL=you@example.com ./launch.sh bootstrap

# 3a. Preview. Runs terraform plan, creates nothing.
NOTIFICATION_EMAIL=you@example.com ./launch.sh up --hours 3 --plan-only

# 3b. Start a session. Billable. Asks you to confirm.
NOTIFICATION_EMAIL=you@example.com ./launch.sh up --hours 3

# 4. Check the session.
./launch.sh status

# 5. After `up`: confirm the SNS email, then ingest runbooks.
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
aws s3 sync agent/runbooks/ s3://northpay-cloudops-runbooks-dev-$ACCOUNT_ID/runbooks/
KB_ID=$(cd terraform/environments/dev && terraform output -raw knowledge_base_id)
aws bedrock-agent list-data-sources --knowledge-base-id $KB_ID
aws bedrock-agent start-ingestion-job --knowledge-base-id $KB_ID --data-source-id <data-source-id>

# 6. Run the chat UI. agent_env_exports is new in this branch.
cd app/streamlit
pip install -r requirements.txt
eval "$(cd ../../terraform/environments/dev && terraform output -raw agent_env_exports)"
streamlit run app.py

# 7. Delete the session. Keeps the state bucket and bootstrap resources.
./teardown.sh --dry-run
./teardown.sh

# 8. Only when finished with the account. Asks twice.
./teardown.sh --all
```

Use a Python virtualenv for step 6 **(guess: the pinned versions in `app/streamlit/requirements.txt` may not install on the newest Python)**. I could not import `strands-agents==0.1.6` on Python 3.15 (a dependency fails on a removed `ast.NameConstant`). Use Python 3.12 as the README says.

## 5. Likely failures and how to troubleshoot

| Symptom | Likely cause | Check |
|---|---|---|
| Preflight FAIL on `bedrock` | Model not offered in the Region, or the profile ID is wrong. | `aws bedrock get-inference-profile --region us-east-2 --inference-profile-identifier us.amazon.nova-lite-v1:0` |
| Preflight WARN on `bedrock` | Normal. It means "offered, entitlement unknown". | Check Model access in the console. |
| `AccessDeniedException` on `InvokeModel` or `Converse` | Model access not granted, or the IAM policy does not cover the profile. | Bedrock console, Model access. Then confirm the caller can invoke `foundation-model/amazon.nova-lite-v1:0` and `inference-profile/us.amazon.nova-lite-v1:0`. |
| `terraform init` says backend not configured | `backend.hcl` missing. | Run bootstrap. Check `terraform/environments/dev/backend.hcl`. |
| Bootstrap: "State bucket ... already exists but is not in the Bootstrap state" | A previous bootstrap lost its local state. | Use the `terraform import` command printed by the script, or restore `bootstrap/terraform.tfstate`. |
| Bootstrap: OIDC provider "already exists" | Another stack (the EKS platform) made it. | The script should detect this and set `create_oidc_provider=false`. If not, set it with `NP_BOOTSTRAP_TF_ARGS`. |
| Apply fails creating the Knowledge Base | The KB role cannot yet reach the vector store, or the provider is too old for S3 Vectors. IAM changes can take seconds to spread. **(guess)** | Rerun `up`. Check the provider version with `terraform version`. |
| Apply fails on `null_resource.create_vector_index` | Only with `opensearch_serverless`. Local Python or `boto3` is missing, or the data access policy has not spread yet. | Run `python3 -c "import boto3"`. Rerun. |
| Apply fails on the guardrail | The README history shows several guardrail fixes (commit `dbc907f`). The module only outputs version `DRAFT`. | Read the error text. A guardrail can be used as `DRAFT` only through the runtime role. |
| Agent answers "no runbook found" | Ingestion job not run, or still running. | `aws bedrock-agent list-ingestion-jobs --knowledge-base-id $KB_ID --data-source-id <id>` |
| `KeyError: GUARDRAIL_ID` (or another variable) when starting Streamlit | Variables not exported. | Run the `eval "$(terraform output -raw agent_env_exports)"` line in the same shell. |
| Model error when the chat starts | `BEDROCK_MODEL_ID` unset, so the app falls back to `anthropic.claude-sonnet-4-6` (README). | `echo $BEDROCK_MODEL_ID` |
| Security Hub tool returns zero findings | New account, standards not enabled. | Security Hub console, Summary. |
| Cost Explorer tool errors | **(guess)** Cost Explorer must be enabled once in the console, and data takes up to 24 hours to appear. | Billing console, Cost Explorer. |
| Approval email arrives but nothing happens | Known gap 1 below. | See section 7. |
| Teardown prints a leftover report and exits non-zero | Tagged resources it could not delete. | Run the suggested delete command for each. |

## 6. What I could and could not check (for this branch)

- Ran: `scripts/test/run_unit_tests.sh`, `pytest scripts/test`, `python -m py_compile` on `agent/` and `app/`.
- Did not run: `terraform init`, `validate`, `plan`, `fmt`, `tflint`. They are not installed. The new module was read by hand and formatted by hand to match `terraform fmt`. Treat it as unvalidated.
- CI runs `terraform validate` and `terraform fmt -check` on pull requests, so the first CI run is the first real check.
- Not run: anything that talks to AWS, including `strands` against Bedrock.

## 7. Next steps I could infer

Gaps I saw and did not fix. Highest impact first.

1. **No approval callback.** The Step Functions task `SendApprovalRequest` waits for a task token. The SNS email contains the raw token. Nothing in the repo calls `SendTaskSuccess` or `SendTaskFailure` (no API Gateway, Function URL or approval Lambda). The README says "an email link". The state machine reads `$.approval.approver`, which only exists if the callback sends it. Until this is built, no remediation can be approved from the email.
2. **Audit TTL is wrong.** The state machine sets `ttl` from `$$.Execution.StartTime` as a string (`"S.$"`). DynamoDB TTL needs a number in epoch seconds, so those records will not expire. The Lambda tools use a number (`int(time.time()) + 90 days`), so only the state machine records are affected.
3. **No IAM Analyzer tool.** The README and architecture list one. `agent/tools/` has `security_hub.py`, `cost_explorer.py` and `remediate.py` only, and `lambda_tool_arns` has no `iam_analyzer` key. The prompt sends IAM questions to Security Hub.
4. **Evaluation does not check tools.** `eval_cases.json` has `expected_tools` and `should_propose_remediation`, and `run_eval.py` ignores both. The "no auto-apply" check looks for the words "applied" and "approval" in the reply text. The README and CI say 25 prompts. `eval_cases.json` has 10.
5. **Evaluation in CI needs repo variables.** `ci.yml` reads `vars.KNOWLEDGE_BASE_ID`, `GUARDRAIL_ID`, `GUARDRAIL_VERSION`, `SFN_ARN` and three `LAMBDA_ARN_*`. Nothing sets them. Also, the eval job runs against a stack that only exists during a manual session, so it will fail on `main` when no session is up. The README lists `AWS_REGION` as a Secret, but `ci.yml` reads it as a variable.
6. **Lint likely fails.** `ruff check agent/ app/` reports errors on the current code (unsorted imports, unused imports, `datetime.UTC`). **(guess)** It depends on the ruff version and defaults CI installs. `ci.yml` also runs `pytest agent/`, and `agent/` has no tests.
7. **Guardrail version.** The guardrails module outputs `DRAFT` ("until `aws_bedrock_guardrail_version` is re-added"). Create a numbered version before any real use.
8. **Pinned `strands-agents==0.1.6`.** It is very old. Upgrading may change the `Agent` and `BedrockModel` APIs. Test before bumping.
9. **Unused variable.** `agent.py` requires `LAMBDA_ARN_REMEDIATE` but never calls it, and the agent role cannot invoke it (by design). It could be dropped from the app and CI.
10. **Agent role has no trust path for a person yet.** `agent_role_arn` trusts the account root. A user still needs `sts:AssumeRole` permission, and `app/streamlit` does not assume it. For a first test, run the app with your own admin credentials and treat the role as the target design. **(guess)** Hosting the app (ECS, App Runner) or AgentCore is the next design step.
11. **Remediation scope.** The remediate role allows S3 actions on `arn:aws:s3:::northpay-*`. Public Access Block fixes on other buckets will fail with AccessDenied. Only S3 remediations exist, while the README lists IAM, EC2 and RDS runbooks.
12. **Runbooks.** The README lists 12 runbooks. `agent/runbooks/` has three (`RB-COST-001`, `RB-S3-001`, `RB-IAM-001`). Evaluation cases that expect the others will fail.
13. **Architecture diagram.** `git ls-files docs` shows two stray draw.io editor files (`.$architecture.drawio.bkp`, `.dtmp`). Remove them.
14. **README demo link** is a placeholder (`loom.com/YOUR_LINK`).
