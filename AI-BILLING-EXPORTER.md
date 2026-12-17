# AI billing exporter

The AI billing exporter collects your **Anthropic (Claude)**, **OpenAI** and (on AWS, from release 0.6.0) **Amazon
Bedrock** cost and usage every day, converts it to **FOCUS 1.5** (the FinOps standard bill format) and writes it to
**your own S3 bucket**, in your AWS account. It runs as one AWS Lambda; your admin keys stay in your account's Secrets
Manager. It reads only cost and token counts, never prompts or answers.

Optionally it splits each bill line **per team, person or agent**, from your LLM gateway's logs (LiteLLM, Langfuse,
any other through a simple usage record) or, for Bedrock, from Bedrock's own invocation logs. The bill stays the
truth: the split never changes the total.

On **Azure**, the same exporter runs as an Azure Function: see [Install on Azure](#install-on-azure) below. On **GCP**,
it runs as a Cloud Run job: see [Install on GCP](#install-on-gcp).

## What you need

| For | You need |
|---|---|
| Claude | An **Anthropic Admin API key** (`sk-ant-admin...`): Claude Console → Settings → Admin keys. Only organization admins can create one |
| OpenAI | An **OpenAI Admin key** (`sk-admin-...`): OpenAI platform → Settings → Organization → Admin keys |
| Amazon Bedrock | No key: a **Bedrock-only CUR 2.0 export** you create once, and optionally Bedrock's invocation logging (see [Amazon Bedrock](#amazon-bedrock-aws-only)). Release 0.6.0 or later |
| AWS | The AWS CLI signed in to the account that will host the exporter, with rights to create CloudFormation stacks, IAM roles, Lambda, Secrets Manager, SSM, EventBridge and CloudWatch resources. **No right to create buckets is needed** |
| A bucket | An existing S3 bucket in the same account and region. You need to be able to upload to it (the Lambda's code goes to its `ai-exporter/` folder) |
| This machine | `bash`, `curl` and `sha256sum` (or `shasum`) |

Turn on any of them with `--providers` (`anthropic`, `openai`, `aws-bedrock`; default `anthropic,openai`).

## Install

```bash
./setup-ai-exporter.sh install --release ai-exporter-<version> --bucket <your bucket>
```

Use the newest release (`ai-exporter-0.6.0` or later for Bedrock).

To let CloudPi read the files, add the two values from CloudPi's AI cost export onboarding screen:
`--cloudpi-account-id <id> --cloudpi-external-id <id>`. The install ends by printing what to enter on that screen: the
bucket, the folder and the read role.

The script:

1. asks for the admin keys with a hidden prompt (or reads `ANTHROPIC_ADMIN_KEY` / `OPENAI_ADMIN_KEY`);
2. downloads the release from GitHub and checks the Lambda zip and the template against their SHA-256s;
3. checks the bucket, and uploads the zip to its `ai-exporter/` folder;
4. deploys the CloudFormation stack `cloudpi-ai-exporter`;
5. stores the keys in the stack's secrets (through a private temporary file, never on a command line);
6. shows what the next run will collect (a dry run).

Useful options: `--providers openai` (only one provider), `--backfill-months 6` (earlier months to collect once;
the default 2 gives 3 months with the current one), `--alarm-email you@company.com` (be told when a run fails),
`--region`, `--requester-mode hashed` (hash user ids, names, e-mails and API keys; **CloudPi needs the default `full`**
for its per-user and per-key views, so use `hashed` only if the files are not for CloudPi). Add `--dry-run` to see
every change without making it. `--help` lists everything.

**Your bucket.** The script never creates a bucket, changes its settings or deletes it. The exporter reads and writes
only inside its folder (`ai-billing/`; `--output-prefix` to change). It can also list the bucket's file names. A bucket with its own KMS key works
when the key's policy lets this account's IAM roles use it. Run logs are small, but are not
deleted by themselves in your own bucket: add a lifecycle rule on `ai-billing/_runs/` (90 days, say). A stack
installed by an older release keeps the bucket it created.

**Checking the download.** The installer checks the zip and the template against the SHA-256s in the release's
manifest, which catches a damaged download. Because the manifest comes from the same release, it does not prove the
release itself is genuine: for that, get both SHA-256s from CloudPi through another channel and pass them with
`--expect-sha256 <zip sha256> --expect-template-sha256 <template sha256>`; the install then stops unless both files
match exactly. Pin both: the template creates the IAM roles, so checking only the zip is not enough.

Each stack has its own small state file next to the script (`.cloudpi-ai-exporter.<stack>.state`, ids only). Use
`--stack <name>` with every command to manage a second install (a second install in another region also needs its
own `--stack` name).

## What it creates

| Resource | Purpose |
|---|---|
| Lambda `cloudpi-ai-exporter-exporter` | Does the work, once a day at 06:00 UTC (`--schedule` to change) |
| Secrets `cloudpi-ai-exporter/anthropic`, `/openai` | The admin keys (Bedrock needs none) |
| SSM parameter `/cloudpi-ai-exporter/config` | The settings |
| CloudWatch alarm (+ e-mail if given) | Fires when a run fails |
| IAM roles | The Lambda's role (only what it needs: with Bedrock on, also read-only access to your export folder, `bedrock:GetInferenceProfile` and Logs Insights on the log groups you add); optionally CloudPi's read-only role |

## How a run works

Once a day the Lambda works out which months to collect: the current month; the previous month too until the 7th
(providers still revise it); any month that failed in the last 3 months (or anywhere in the backfill period); and the
backfill months, until each of them has a result. It then collects them **one after another** (all of Anthropic's,
then all of OpenAI's). If one fails, the others still run; the failed month is retried the next day and the alarm
fires. Two runs never write the same month at once.

**Corrections after the 7th are not picked up on their own.** If a provider revises a month after the 7th of the
next month (a late credit, for example), refresh that month once by hand:

```bash
aws lambda invoke --function-name cloudpi-ai-exporter-exporter --cli-binary-format raw-in-base64-out \
    --payload '{"mode": "task", "run_id": "fix-2026-10", "provider": "openai", "month": "2026-10", "reason": "retry"}' out.json
```

**A month that has data is never replaced by an empty answer, or by one whose total is less than half.** The old
files stay, the run fails and the month is retried. If the smaller month is right (a big refund, say), run it as above
with `"allow_smaller": true` in the payload. A negative amount is written as `ChargeCategory` `Credit`.

## What is written where

```
s3://<your bucket>/ai-billing/
  source=ai_focus/provider=anthropic/year=2026/month=11/
      part-<assemblyId>.parquet  all FOCUS 1.5 rows of the month (a new name each time the month is rewritten)
      manifest.json              written last: it names the month's one parquet file; read the month through it
  source=ai_focus/provider=openai/...
  source=ai_focus/provider=aws-bedrock/...   Amazon Bedrock (see Amazon Bedrock below)
  _state/<provider>/months/<YYYY-MM>.json    each month's result
  _runs/<run id>/<provider>-<YYYY-MM>.json   what each run did
```

Every file is FOCUS 1.5. Besides cost, tokens, model and token type, each row names the Anthropic workspace or OpenAI
project (`SubAccountId` / `SubAccountName`; Anthropic's default workspace is "Default workspace"), the user and API key
(`PrincipalId`, `CredentialId`, `RequesterDetails`), the API key again as the FOCUS resource (`ResourceId`,
`ResourceName`, `ResourceType` = "API Key"), and tags for project rules: `workspace`, `ant_workspace`,
`ant_api_key_id`, `ant_api_key_name`, `ant_actor` (Anthropic) and `project`, `oai_project`, `oai_api_key_name`,
`oai_user` (OpenAI).

`RegionId` / `RegionName` say where the provider processed the requests, when the bill says so: for OpenAI the
project's data residency (`GLOBAL`, `US`, `EU`, ...), for Anthropic the `inference_geo` the usage ran in. These are the
providers' processing regions, not AWS regions; empty when the bill doesn't say.

Only cost and usage totals are collected, never prompts or responses.

**Two installs that share a bucket** need different `--output-prefix` folders, or they overwrite each other's files.

## Cost per team and user through an LLM gateway (optional)

When your apps call OpenAI or Anthropic through a gateway such as LiteLLM, the provider's bill sees only the gateway's
key: every call looks like one user. The exporter can split each bill line by the gateway's own logs, so the FOCUS
file shows which team, user or tag used it. The bill stays the truth: the split shares out the billed cost by each
slice's tokens, and never changes the total.

**1. Let LiteLLM write its logs to S3** (in your account; the exporter only reads them; on Azure and GCP, see
[Gateway sources on Azure](#install-on-azure) and [on GCP](#install-on-gcp)):

```yaml
litellm_settings:
  callbacks: ["s3_v2"]
  turn_off_message_logging: true     # usage only: no prompts or responses in the logs
  s3_callback_params:
    s3_bucket_name: acme-litellm-logs
    s3_region_name: us-east-1
    s3_path: gateway-logs            # the folder: give bucket and folder to --logs below
    s3_batch_file_upload: true       # required for volume: many calls per file (see Volume below)
```

- Keep the logs at least **38 days** (an S3 lifecycle rule): providers revise last month until the 7th.
- **Turn on batched upload** (`s3_batch_file_upload: true`). Without it LiteLLM writes every call as its own file,
  and a run reads about 100,000 calls (see Volume below).
- Hour folders and team or key folders are read too.
- Set `LITELLM_LOCAL_MODEL_COST_MAP=True` on the gateway so it does not fetch a price list at start; the exporter
  uses the bill's prices, never the gateway's.
- Who a call belongs to comes from the call itself. Put the employee id in the request's `user`, give keys a team,
  and add tags for anything else: `{"metadata": {"tags": ["cost_center=4410", "app=search"]}}`. Keys used by agents or
  services: create them without a user, so their calls go to the team or key, not to a person.

**2. Tell the exporter where the logs are:**

```
./setup-ai-exporter.sh add-gateway-source --logs s3://acme-litellm-logs/gateway-logs
```

The logs name the provider, team, user and key, so nothing else is needed for one gateway: it splits every OpenAI and
Anthropic bill line. **The logs do not name the OpenAI project or Anthropic workspace.** If some of your projects don't
go through the gateway, their rows are split too (the teams' totals stay right while the projects pay the same prices).
To prevent that, name the ones that do: `--openai-projects proj_9xY --anthropic-workspaces wrkspc_01`. With two
gateways each needs its own scope and `--name`: a bill line is split by one gateway only.

Add `--kms-key-arn <arn>` when the log bucket uses SSE-KMS. The command changes only the gateway settings of the stack,
and gives the Lambda read access to that folder only. If one gateway serves several OpenAI projects or Anthropic
workspaces, say which calls belong to which with `add-account-map --source litellm --provider openai
--account proj_9xY --model-id <LiteLLM deployment id>` (or `--api-base`, `--key-alias`); without it the split is
pooled over the scope.

**What you get.** Each split bill line becomes one row per slice, with the FOCUS allocation columns:
`AllocatedMethodId` = `TOKEN_SHARE`, `AllocatedResourceId` / `AllocatedResourceName` (the slice: team, user, key alias
and tags), `AllocatedTags`, and in `AllocatedMethodDetails` the slice's ratio and tokens. Tokens the gateway did not
see (calls made around it) stay in one more row with no slice, so the rows still add up to the bill line exactly.
The run log's `gateway` block shows the coverage per day, the files read, and any source that could not be read: its
lines are written unsplit in that run, and the month's next run splits them again.

How to read the `gateway` block:

| Field | What it counts |
|---|---|
| `days[]`: `billed_tokens`, `logged_tokens_matched`, `coverage` | The whole day, every run: tokens on the bill, tokens the gateway logged for them, and their ratio |
| `sources[]`: `files_listed` | The log files the source has for the month's days now |
| `sources[]`: `files_read`, `lines_read`, `lines_kept` | Only what **this run** read. The exporter keeps each day's token totals (in `_state/`) and reads a log file again only when it is new or changed, so a run after one with no new logs shows `0` here while the days still show their full coverage |
| `sources[]`: `days_retotalled` | The days this run counted again from the logs (empty: every day came from the kept totals) |
| `sources[]`: `catching_up`, `days_deferred` | Days left for the next run, when the logs were too many for one run |

A month with no usage is still written, with `row_count` 0 in its manifest: it means the month was read and is empty,
not that it is missing.

**Why not LiteLLM's own FOCUS export?** It prices calls with LiteLLM's price list, not your bill (no discounts, batch
or cache pricing as billed), so it does not add up to the invoice. The exporter uses only the token counts from the
logs and keeps the cost from the bill.

**Volume.** What one daily run reads per gateway depends on how LiteLLM writes its logs:

| LiteLLM writes | One run reads |
|---|---|
| Batches, many calls per file (S3 with `s3_batch_file_upload: true`; GCS by default) | about **300,000 calls a day** |
| One file per call (S3 without batched upload; Azure always) | about **100,000 calls** (measured: 3,042 files in 12 s, 32 read at once); each file is still one request |

A bigger volume, or a gateway's first month, is read over several runs: until then those days show as not covered
(`catching_up` in the run log), and the cost is never lost or counted twice.

### Langfuse AI Gateway

The exporter reads Langfuse's **Blob Storage export** (Langfuse v4.88 or later, AI Gateway on) and splits each bill
line by **agent**, owner, environment, key and caller.

**1. Set up Langfuse** (in your Langfuse; the exporter only reads the export):

| Setting | Value |
|---|---|
| AI Gateway ingestion mode | **usage**: tokens and metadata only, no prompt or answer text |
| Gateway keys | **one key per agent**, with metadata set by an admin, for example `agent=code-review-bot`, `owner=dev`, `env=prod`. The agent comes **only** from this metadata: an app can't claim another agent. |
| Caller (optional) | the app sends `langfuse-user-id: <person>` on each call. A person's own key is shown as its owner's name, never their e-mail. |
| LLM connections | one per provider key, for example `openai-acme`, `anthropic-acme` |
| Blob Storage export | on the **ai-gateway** project; S3 (or Azure Blob / GCS for those installs); **file type JSONL**, gzip; any frequency (every 20 minutes to weekly); full history; every field group **except `io` and `prompt`** |
| Retention | keep the export **38 days** |

**2. Tell the exporter where the export is** (the folder is the export's prefix and the project id), and which
connections bill **directly** to OpenAI or Anthropic. A connection you don't list (Azure OpenAI, Bedrock, Vertex, a
proxy) is another bill and is never split:

```
./setup-ai-exporter.sh add-gateway-source --type langfuse --logs s3://acme-langfuse-export/cloudpi-export/<project id> \
    --connection openai-acme=openai --connection anthropic-acme=anthropic
```

Connection names and metadata field names may use letters, digits, `_`, `.`, `:` and `-` (rename a connection that
has spaces). Optional:

- `--agent-key <field>` when the agent's metadata field isn't called `agent`;
- `--slice-keys owner,env` to keep only some of the key's metadata fields (by default all of them are kept);
- if one Langfuse connection is one OpenAI project (or Anthropic workspace), say so:
  `add-account-map --source langfuse-prod --provider openai --account proj_9xY --connection openai-acme` (the
  connection must be one of the source's, under the same provider).

To change a source between `langfuse` and another type, remove it and add it again: account-map entries match on each
type's own fields.

**What you get:** the same rows as for LiteLLM, with the slice made of the key's fields, for example
`AllocatedResourceId` = `agent=code-review-bot;env=prod;key_alias=code-review-bot;owner=dev`, plus `end_user` when the
app sent a caller. In hashed mode the people (`user`, `end_user`, `owner`) and the key name are hashed; the agent and
environment stay readable.

**How it is read:**

- Only windows whose manifest exists are read (Langfuse writes the manifest last), each data file once.
- A window across midnight, or a weekly window, feeds every day it spans; each call goes to its own UTC day.
- A late or re-exported window re-totals its days; a call repeated in another window of the same day counts once.
- Each day ends as one totals file in the exporter's own bucket (tokens only; no call-level record is kept).
- An export that isn't JSON lines stops this source with "set the export's file type to JSONL"; its bill lines are
  written unsplit until it is fixed.

### Any other gateway: the CloudPi usage record

For a gateway the exporter has no reader for (an in-house proxy, Kong, Portkey, Cloudflare, API Management, a script),
write one **CloudPi usage record** per billed call into your bucket, in UTC day folders (JSON lines, gzip optional,
any file names), and add it with `--type cloudpi_record`:

```
<prefix>/2026-12-03/part-0001.jsonl.gz
```
```json
{"event_id": "resp_8f2c...", "timestamp": "2026-12-03T05:31:40Z", "provider": "anthropic",
 "model": "claude-haiku-4-5", "account": "default",
 "usage": {"non_cache_input_tokens": 18, "output_tokens": 16, "cache_read_input_tokens": 0},
 "tags": {"team": "development", "user": "abc1", "app": "checkout"}}
```

| Field | |
|---|---|
| `event_id`, `timestamp`, `provider`, `model`, `usage` | required. `timestamp` = request start with a time zone; `provider` = `openai` or `anthropic` (the bill the call is on) |
| `usage` | whole numbers: `non_cache_input_tokens`, `output_tokens`, `cache_read_input_tokens`, `cache_write_input_tokens`, and `cache_write_5m` / `cache_write_1h` (Anthropic; they must add up to the write) |
| `tags` | optional, at most 32: who the call belongs to |
| `account`, `status`, `api_key_id`, `model_id`, `service_tier`, `is_batch`, `schema_version` | optional |

The record is **strict**: a field that may hold prompt or answer text (`messages`, `prompt`, `response`, `input`, ...)
or any field not listed refuses the record, and refused records are counted by reason in the run log. Ways to produce
it: a few lines in your proxy after each provider call (take `usage` from the provider's answer), a small function
behind your gateway's log hook (Kong http-log, a Portkey webhook, Cloudflare Logpush), or a daily job that writes
yesterday's folder. In a Python proxy, after an Anthropic call:

```python
u = response.usage                      # the provider's own counts; never the prompt or the answer
record = {"event_id": response.id, "timestamp": started_at.isoformat(), "provider": "anthropic",
          "model": response.model, "tags": {"team": team, "user": user_id},
          "usage": {"non_cache_input_tokens": u.input_tokens, "output_tokens": u.output_tokens,
                    "cache_read_input_tokens": u.cache_read_input_tokens or 0,
                    "cache_write_input_tokens": u.cache_creation_input_tokens or 0}}
buffer.append(json.dumps(record))      # write the buffer to <prefix>/<UTC date>/part-<n>.jsonl.gz every few minutes
```

For OpenAI, `non_cache_input_tokens` = `prompt_tokens` − `prompt_tokens_details.cached_tokens`,
`cache_read_input_tokens` = `cached_tokens`, `output_tokens` = `completion_tokens` (reasoning included).

**Check your files before going live** with the exporter's own parser. It prints how many records would be used and
how many are refused, with the reason and the file and line of each (never the records themselves). It runs anywhere
with Python 3.12: the exporter's package is in the release's GCP file (`ai-exporter-gcp-<version>.tar.gz`):

```bash
VERSION=0.6.0                             # the release you downloaded
tar -xzf ai-exporter-gcp-$VERSION.tar.gz cloudpi_deploy_ai-$VERSION-py3-none-any.whl
python -m venv check-env                  # on Windows use check-env\Scripts\ instead of check-env/bin/
check-env/bin/pip install cloudpi_deploy_ai-$VERSION-py3-none-any.whl
check-env/bin/python -m ai_billing_exporter.gateway.kinds.cloudpi_record.check ./sample-day-folder
```

```
1 file(s): 1 record(s) would be used, 1 refused
  refused content_present: 1   e.g. sample-day-folder/2026-12-03/part-0001.jsonl:2
  anthropic output: 16 tokens
  anthropic uncached_input: 18 tokens
```

It ends with 0 when every record is accepted, 1 when some are refused, 2 when nothing could be read.

## Amazon Bedrock (AWS only)

From release **0.6.0** the exporter also writes your **Amazon Bedrock** cost, and can split it per team, person and
agent. It needs no key: the cost comes from **your own AWS bill**, and the split from **Bedrock's own invocation
logs**. The exporter only reads both.

```
 apps ─► Bedrock (Converse API + requestMetadata) ─► AWS bill ─► Bedrock-only CUR 2.0 export (your bucket) ─┐
            └─► invocation logs in CloudWatch (tokens, caller, metadata; text delivery off) ────────────────┴─► exporter
```

You set up three things once: a Bedrock-only bill export (step 1), invocation logging (step 2) and, in your apps, a
little metadata per call (step 3). The exporter never creates or changes any of them.

**1. A Bedrock-only bill export.** AWS **Data Exports** writes your bill (CUR 2.0) to S3 daily, and an SQL query
chooses its columns and rows. This one keeps **only the Bedrock lines**, so the exporter never sees the rest of your
bill. The console can't set the `WHERE` part or the caller option, so use the CLI:

```bash
ACCOUNT=$(aws sts get-caller-identity --query Account --output text | tr -d '\r')
EXPORTBUCKET=acme-bedrock-export-$ACCOUNT; EXPORTPREFIX=bedrock; EXPORTNAME=cloudpi-bedrock-export

# a private bucket that only AWS Data Exports (for your account) may write to
aws s3api create-bucket --bucket $EXPORTBUCKET --region us-east-1
aws s3api put-public-access-block --bucket $EXPORTBUCKET --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
cat > export-bucket-policy.json <<EOF
{"Version":"2012-10-17","Statement":[{"Sid":"EnableAWSDataExportsToWriteToS3AndCheckPolicy","Effect":"Allow",
 "Principal":{"Service":["bcm-data-exports.amazonaws.com","billingreports.amazonaws.com"]},
 "Action":["s3:PutObject","s3:GetBucketPolicy"],
 "Resource":["arn:aws:s3:::$EXPORTBUCKET","arn:aws:s3:::$EXPORTBUCKET/*"],
 "Condition":{"StringLike":{"aws:SourceAccount":"$ACCOUNT",
   "aws:SourceArn":["arn:aws:cur:us-east-1:$ACCOUNT:definition/*","arn:aws:bcm-data-exports:us-east-1:$ACCOUNT:export/*"]}}}]}
EOF
aws s3api put-bucket-policy --bucket $EXPORTBUCKET --policy file://export-bucket-policy.json

# the export: only Bedrock lines, with who called (INCLUDE_IAM_PRINCIPAL_DATA)
cat > bedrock-export.json <<EOF
{"Name": "$EXPORTNAME", "Description": "Bedrock-only CUR 2.0 for the CloudPi AI billing exporter",
 "DataQuery": {
  "QueryStatement": "SELECT bill_billing_period_start_date, bill_payer_account_id, bill_billing_entity, line_item_usage_start_date, line_item_usage_account_id, line_item_iam_principal, line_item_product_code, product_servicecode, line_item_usage_type, line_item_operation, line_item_resource_id, line_item_line_item_type, line_item_usage_amount, line_item_unblended_cost, line_item_net_unblended_cost, line_item_currency_code, pricing_public_on_demand_cost, product_region_code, product, resource_tags FROM COST_AND_USAGE_REPORT WHERE line_item_product_code = 'AmazonBedrock' OR bill_billing_entity = 'AWS Marketplace'",
  "TableConfigurations": {"COST_AND_USAGE_REPORT": {"TIME_GRANULARITY": "DAILY", "INCLUDE_RESOURCES": "TRUE",
    "INCLUDE_IAM_PRINCIPAL_DATA": "TRUE", "INCLUDE_MANUAL_DISCOUNT_COMPATIBILITY": "FALSE", "INCLUDE_SPLIT_COST_ALLOCATION_DATA": "FALSE"}}},
 "DestinationConfigurations": {"S3Destination": {"S3Bucket": "$EXPORTBUCKET", "S3Prefix": "$EXPORTPREFIX", "S3Region": "us-east-1",
   "S3OutputConfigurations": {"OutputType": "CUSTOM", "Format": "PARQUET", "Compression": "PARQUET", "Overwrite": "OVERWRITE_REPORT"}}},
 "RefreshCadence": {"Frequency": "SYNCHRONOUS"}}
EOF
aws bcm-data-exports create-export --region us-east-1 --export file://bedrock-export.json
aws bcm-data-exports list-exports --region us-east-1 --query "Exports[?ExportName=='$EXPORTNAME'].ExportStatus.StatusCode" --output text   # HEALTHY
```

What the query does:

| Part | Why |
|---|---|
| `SELECT …` | only what the exporter needs: day, account, **who called** (`line_item_iam_principal`), model (`line_item_resource_id`, `line_item_usage_type`), tokens (`line_item_usage_amount`, in thousands), cost (unblended and net), region and your cost-allocation tags |
| `WHERE line_item_product_code = 'AmazonBedrock'` | the Bedrock lines (Amazon, Meta, Mistral and other models) |
| `OR bill_billing_entity = 'AWS Marketplace'` | models AWS bills through the Marketplace (for example Claude); the exporter keeps only the Bedrock ones |
| `INCLUDE_IAM_PRINCIPAL_DATA`, `INCLUDE_RESOURCES` | add the caller and the model to each line |

AWS writes the first files **8 to 24 hours** later, then about daily, from the current month on, to
`s3://<bucket>/<prefix>/<export name>/metadata/BILLING_PERIOD=YYYY-MM/` and `.../data/...`. For earlier months, ask
AWS Support to backfill the export. Already have a full CUR 2.0 export (with `INCLUDE_IAM_PRINCIPAL_DATA`)? The
exporter can read that instead (`--aws-bedrock-full-cur`), but the Bedrock-only export is smaller and shows it nothing
else.

**2. Invocation logging, with prompt text off.** In **every region your apps call Bedrock from**: create the log group
and keep it 14 to 30 days (the exporter keeps each finished day's totals itself):

```bash
MSYS_NO_PATHCONV=1 aws logs create-log-group --log-group-name /aws/bedrock/invocations --region us-east-1
MSYS_NO_PATHCONV=1 aws logs put-retention-policy --log-group-name /aws/bedrock/invocations --retention-in-days 30 --region us-east-1
```

(`MSYS_NO_PATHCONV=1` only matters in Git Bash on Windows, which would otherwise turn `/aws/...` into a Windows path.)
Then Bedrock console → **Settings** → **Model invocation logging** → on, with **all data types off** (text, image,
embedding, video), destination **CloudWatch Logs only**, log group `/aws/bedrock/invocations`, service role **Create
and use a new role**. The logs then hold the time, caller, model, token counts and the call's metadata, and **no
prompt or answer**. Check with `aws bedrock get-model-invocation-logging-configuration --region us-east-1`
(`"textDataDeliveryEnabled": false`). CloudWatch charges for ingestion (about $0.50 per GB in us-east-1; a record is
about 1-2 KB with text off) and for the exporter's daily queries (about $0.005 per GB scanned).

**3. Metadata in your apps.** Without it, Bedrock cost is still split **per caller** (each IAM user or role). For team,
person or agent, add `requestMetadata` to each **Converse** call (`converse` / `converse_stream`; `InvokeModel` doesn't
take it):

```python
bedrock = boto3.client("bedrock-runtime", region_name="us-east-1")
bedrock.converse(modelId="us.amazon.nova-lite-v1:0", messages=[{"role": "user", "content": [{"text": "Hello"}]}],
                 requestMetadata={"team": "platform", "user": "asha", "agent": "support-bot"})
```

AWS's limits: up to 16 pairs; keys and values up to 256 characters, from letters, digits, spaces and
`: _ @ $ # = / + , . -`. Request, trace, session and run ids are per call, not per team: the exporter refuses them as
split keys.

**4. Install, and connect the logs.** List **every** provider you use (running `install` again on a stack updates it,
and asks again for the admin keys):

```bash
./setup-ai-exporter.sh install --release ai-exporter-0.6.0 --bucket <your bucket> \
    --providers anthropic,openai,aws-bedrock --aws-bedrock-cur s3://$EXPORTBUCKET/$EXPORTPREFIX/$EXPORTNAME
MSYS_NO_PATHCONV=1 ./setup-ai-exporter.sh add-gateway-source \
    --aws-bedrock-logs cloudwatch:/aws/bedrock/invocations --regions us-east-1
```

| Option | Meaning |
|---|---|
| `--providers …,aws-bedrock` | turns Bedrock on (`--providers aws-bedrock` alone asks for no key) |
| `--aws-bedrock-cur s3://<bucket>/<prefix>/<export name>` | where the export is; before its first delivery the script only warns |
| `--aws-bedrock-full-cur` | that location is your full CUR 2.0 export |
| `--aws-bedrock-billing-account <account id>` | optional check: the export's bill must be of this AWS account |
| `--aws-bedrock-logs cloudwatch:<log group> --regions <list>` | the log group, in every region listed (or `s3://<bucket>/<prefix>` for logs delivered to S3) |
| `--slice-keys <keys>` | the `requestMetadata` keys to split by (default `team,user,project,agent`) |
| `--aws-bedrock-accounts <ids>` | only these AWS accounts' calls (default: all in the logs) |

The stack gets **read-only** access to the export folder, `bedrock:GetInferenceProfile`, and Logs Insights queries on
the listed log groups only. A Bedrock log source needs no `add-account-map` (its logs name the account), and
`set-gateway-source` keeps whatever you don't give again.

**What you get** in `ai-billing/source=ai_focus/provider=aws-bedrock/`: every Bedrock line of the month, so the
month's total equals the Bedrock cost on your bill. Token lines are split by the logs, per caller: one row per
metadata slice (`AllocatedResourceId` such as `agent=support-bot;team=platform;user=asha`), plus one row for that
caller's calls without logs or metadata. Other lines (provisioned throughput, guardrails, knowledge bases, credits,
tax) are written as billed. `PrincipalId` is the caller (an assumed role shows as its role), `ServiceProviderName` is
`AWS`, `x_Provider` is `aws-bedrock`, and your cost-allocation tags are in `Tags`. The month's `manifest.json` also has
`billing_account`, `accounts`, `source_total` (the bill's Bedrock cost per AWS account), `bill_as_of` (when AWS
delivered the export) and `coverage` (the days with logs). The run log's `gateway` block shows, per day, the tokens
billed, the tokens logged and their ratio.

**Months the export doesn't cover** (before it was created, or a new month on its 1st before AWS delivers it) are
written **empty, with a warning** ("the export starts at …", "not delivered yet"); the run is still `ok`. A wrong
location fails the month ("no manifest for …"). Bedrock calls made **through LiteLLM**, or in a region without logging,
stay with their caller, unsplit. Bedrock is AWS only: the Azure and GCP scripts refuse `aws-bedrock`.

## Day to day

| Task | Command |
|---|---|
| See the stack and the last run | `./setup-ai-exporter.sh status` |
| Run now instead of waiting | `./setup-ai-exporter.sh run-now` |
| New admin key (rotation) | `./setup-ai-exporter.sh set-key anthropic` (or `openai`) |
| Gateway sources | `add-gateway-source`, `set-gateway-source`, `remove-gateway-source`, `add-account-map`, `list-gateway-sources` (all take `--dry-run`) |
| Move to a new release | `./setup-ai-exporter.sh upgrade ai-exporter-<version>` (settings and keys stay) |
| Remove | `./setup-ai-exporter.sh uninstall` (your bucket and its files stay; `--delete-data` works only for a bucket an older release created) |

### Upgrading from a release before 0.5.0

Those releases wrote the files to `ai-billing/org=<id>/`. From 0.5.0 they go straight to `ai-billing/`. After `upgrade`:

1. **In CloudPi, change the folder to `ai-billing`.** Until then CloudPi keeps reading the old folder, and its costs stop
   updating.
2. **Collect the older months again.** The exporter counts them as done, so they stay in the old folder. Refresh each
   one by hand, as under [How a run works](#how-a-run-works).
3. Delete the old `org=<id>/` folder once CloudPi shows every month from the new one.

With `--requester-mode hashed`, the hashes of people and keys change too, because they no longer include the org id.
Going back to a release before 0.5.0 is not supported.

## Install on Azure

The same exporter, the same files and the same commands, with `setup-ai-exporter-azure.sh`. Everything it creates is
one **deployment stack** in one resource group:

| Created | What for |
|---|---|
| A small storage account `aihost...` | The function's own (its code package and queue): Azure Functions needs one. No billing data goes there |
| Key Vault | The admin keys (`anthropic-admin-key`, `openai-admin-key`), stored by the script, never by the template |
| A function app on Flex Consumption (Python 3.12) | The daily run (timer, 06:00 UTC) and runs on request (queue `ai-exporter-runs`); a run has no time limit to worry about |
| A managed identity | The function signs in with it everywhere: no keys or connection strings are stored. Shared-key access is off on its storage account |
| Application Insights and an alert | A failed run raises the alert (and e-mails `--alarm-email` if given) |

**You need:** the Azure CLI **2.64 or newer**, signed in (`az login`) with **Owner** (or Contributor and User Access
Administrator) on the resource group **and on your storage account**, because the install gives the function, you and
CloudPi their roles. You also need an existing **storage account and container** for the FOCUS files, in the same
subscription (Data Lake Gen2, that is with the hierarchical namespace on). The region
must offer Flex Consumption: `az functionapp list-flexconsumption-locations` lists them.

```bash
./setup-ai-exporter-azure.sh install --release ai-exporter-<version> --location eastus \
    --container https://<account>.blob.core.windows.net/<container> \
    --cloudpi-principal-id <object id of CloudPi's service principal>
```

| Option | Meaning |
|---|---|
| `--container` | Your existing container for the FOCUS files (asked for if left out). The script never creates, changes or deletes that account or container: it only gives roles on that **one container** (function: Storage Blob Data Contributor; you and CloudPi: Storage Blob Data Reader) |
| `--location` | Azure region (needed when the resource group does not exist yet) |
| `--resource-group` | Resource group to install into (default: the stack name); created if missing, never deleted |
| `--subscription` | Subscription id (default: the Azure CLI's current one) |
| `--cloudpi-principal-id` | CloudPi reads the files with this service principal: it gets **Storage Blob Data Reader** on that container only |
| `--schedule` | Daily run as NCRONTAB with seconds, UTC (default `"0 0 6 * * *"`) |
| `--output-prefix` | Folder in the container (default `ai-billing`) |

`--providers`, `--backfill-months`, `--requester-mode`, `--alarm-email`, `--stack`, `--expect-sha256`,
`--expect-template-sha256` and `--dry-run` work as on AWS. Day to day: `status`, `run-now`, `set-key <provider>`,
`upgrade <tag>` and `uninstall`, all with `--stack` when it is not the default. `uninstall` keeps your storage account
and its FOCUS files (you and CloudPi can still read them), purges the Key Vault, and leaves the resource group. A stack
installed by an older release keeps the account it created (`--delete-data` deletes only such an account). Run logs in
`ai-billing/_runs/` are not deleted by themselves in your own account: add a lifecycle rule if you want that.

**Gateway sources on Azure.** LiteLLM's `azure_storage` logger (a **LiteLLM Enterprise** feature: it refuses to
start without a premium licence) writes one file per call to a container of a Data Lake Gen2 storage account:

```yaml
litellm_settings:
  callbacks: ["azure_storage"]
  turn_off_message_logging: true     # usage only: no prompts or responses in the logs
# environment: AZURE_STORAGE_ACCOUNT_NAME=acmellmlogs, AZURE_STORAGE_FILE_SYSTEM=litellm-logs, and its sign-in:
# AZURE_STORAGE_TENANT_ID / AZURE_STORAGE_CLIENT_ID / AZURE_STORAGE_CLIENT_SECRET (or AZURE_STORAGE_ACCOUNT_KEY)
```

```bash
./setup-ai-exporter-azure.sh add-gateway-source --logs https://acmellmlogs.blob.core.windows.net/litellm-logs
```

The function gets **Storage Blob Data Reader** on that container only, so you need Owner or User Access Administrator
on the log storage account (`--log-subscription <id>` when it is in another subscription). The function reads it with
its managed identity: the account must accept Entra ID sign-in, and if its firewall is on, let the function in.
LiteLLM names its folders by the gateway's local date (with an account key) or writes no folders at all (with Entra
ID), so the exporter dates each file by when it was written instead. Keep the logs **38 days** (a lifecycle
management rule). `set-gateway-source`, `remove-gateway-source`, `add-account-map` and `list-gateway-sources` work as
on AWS; each redeploys the installed release's template with the new gateway settings.
A Langfuse export in Blob Storage works the same way: `--logs .../<container>/<export prefix>/<project id>` and
`--connection` (see [Langfuse AI Gateway](#langfuse-ai-gateway)).

## Install on GCP

The same exporter, the same files and the same commands, with `setup-ai-exporter-gcp.sh`. It runs as a **Cloud Run job**
in your project, built by Cloud Build from the release's source package (no image of ours is pulled from a registry):

| Created | What for |
|---|---|
| Secret Manager secrets `<stack>-anthropic-admin-key`, `<stack>-openai-admin-key` | The admin keys; only the job's service account may read them. Each install has its own (installs made before 0.4.0 keep `anthropic-admin-key` / `openai-admin-key`); a secret of that name that the install did not create is refused, never taken over |
| A Cloud Run job (Python 3.12, no retries, up to 4 hours a run) | Runs the exporter; signs in with its own service account, no key file |
| Cloud Scheduler job `<stack>-daily` | Starts the job daily at 06:00 UTC, as a second service account that may only start it |
| A Cloud Monitoring alert | A failed run raises it (and e-mails `--alarm-email` if given) |

**You need:** the `gcloud` CLI signed in (`gcloud auth login`) as an **Owner** of the project, an existing **GCS bucket**
for the FOCUS files (with uniform bucket-level access, the default for new buckets) whose IAM policy you may change,
and billing turned on
(the install enables the Cloud Run, Cloud Build, Artifact Registry, Scheduler, Secret Manager and Monitoring APIs).

```bash
./setup-ai-exporter-gcp.sh install --release ai-exporter-<version> --region us-central1 --bucket <your bucket> \
    --cloudpi-service-account <CloudPi's reader service account e-mail>
```

| Option | Meaning |
|---|---|
| `--bucket` | Your existing bucket for the FOCUS files (asked for if left out). The script never creates, changes or deletes it: it only gives the job access to its own folder in it (and to the bucket's file names) |
| `--region` | Cloud Run region, for example `us-central1`; it must also offer Cloud Scheduler |
| `--project` | Project id (default: gcloud's current project) |
| `--cloudpi-service-account` | CloudPi reads the files with this service account: it gets **Storage Object Viewer** on that folder only |
| `--schedule` | Daily run as a 5-field cron, UTC (default `"0 6 * * *"`) |
| `--output-prefix` | Folder in the bucket (default `ai-billing`) |

`--providers`, `--backfill-months`, `--requester-mode`, `--alarm-email`, `--stack` (at most 24 characters),
`--expect-sha256` and `--dry-run` work as on AWS. Day to day: `status`, `run-now`, `set-key <provider>`,
`upgrade <tag>` and `uninstall`. `uninstall` keeps the bucket and its FOCUS files (still readable by CloudPi); a stack
installed by an older release keeps the bucket it created (`--delete-data` deletes only such a bucket). Run logs in
`ai-billing/_runs/` are not deleted by themselves in your own bucket: add a lifecycle rule if you want that. The job's built images stay in Artifact Registry (`cloud-run-source-deploy`).

**Gateway sources on GCP.** LiteLLM's `gcs_bucket` logger (a **LiteLLM Enterprise** feature: it refuses to start
without a premium licence) writes batches of calls to a GCS bucket, in one folder per UTC day:

```yaml
litellm_settings:
  callbacks: ["gcs_bucket"]
  turn_off_message_logging: true     # usage only: no prompts or responses in the logs
# environment: GCS_BUCKET_NAME=acme-llm-logs (or acme-llm-logs/gateway-logs), and
# GCS_PATH_SERVICE_ACCOUNT when the gateway does not run with a Google identity of its own
```

```bash
./setup-ai-exporter-gcp.sh add-gateway-source --logs gs://acme-llm-logs
```

The job's service account gets **Storage Object Viewer** on that bucket, so you need permission to change the
bucket's IAM policy (it may be in another project). Keep the logs **38 days** (a lifecycle rule). `set-gateway-source`,
`remove-gateway-source`, `add-account-map` and `list-gateway-sources` work as on AWS; each changes only the job's
settings (no new build).
A Langfuse export in GCS works the same way: `--logs gs://<bucket>/<export prefix>/<project id>` and `--connection`
(see [Langfuse AI Gateway](#langfuse-ai-gateway)).

## Troubleshooting

| You see | Do this |
|---|---|
| `anthropic: credentials rejected (HTTP 401)` (or `openai: ...`) in a run log | The admin key was revoked or is not an Admin key: `set-key <provider>` |
| `has no value yet; run setup-ai-exporter.sh` | The key was never stored: `set-key <provider>` |
| `HTTP 429 on ... after ... retries` | The provider was busy; the month is retried tomorrow automatically |
| `rows add up to ..., the cost endpoint says ...` | The provider's figures did not reconcile; nothing was written. It is retried tomorrow; if it repeats, contact CloudPi support with the run log |
| `unmatched_rows` above 0 in a run log | Some cost could not be tied to a user or key; it is still in the file (as a project or workspace row) |
| `the Lambda zip is damaged` during install | The download was corrupted: run the install again |
| `the provider returned no data for <month>, which has N rows` (or `less than half`) | The provider answered with an empty or much smaller month, so the old files were kept. It is retried tomorrow; if the smaller month is right, run it once with `"allow_smaller": true` (see "How a run works") |
| `another run (...) has been writing <provider> <month>` | Two runs overlapped (the schedule and a manual run); the second one left the month to the first. Nothing to do |
| `the log read hit its hard time limit` | A gateway's logs are too many files to read in one run; the month was still exported. Batch the logs (`s3_batch_file_upload`) |
| `cannot use the bucket ...` (or `storage account`) during install | It doesn't exist, you may not use it, or (AWS) it is in another region: ask its owner |
| `does not use uniform bucket-level access` (GCP) | The job can be limited to its own folder only in a bucket that has it: turn it on, or use another bucket |
| `has a storage account of its own` (Azure) | The stack was installed by an older release and keeps its account: use `--stack <another name>` for a new install |
| `no --alarm-email` warning during install | Failed runs raise a CloudWatch alarm that tells nobody: pass `--alarm-email <address>` |
| `the Azure CLI is version ...; 2.64.0 or newer is needed` | Update the Azure CLI: `az upgrade` |
| `aws-bedrock: no manifest for <month>` | The `--aws-bedrock-cur` location is wrong, or the export never delivered: it must be `s3://<bucket>/<prefix>/<export name>` (the folder holding `metadata/`) |
| `the export starts at <month>, so <month> has no Bedrock bill here` | Normal for months before the export was created; the month is written empty. Ask AWS Support to backfill the export if you need them |
| `<month> is not delivered yet` (Bedrock) | Normal on the first day of a month: AWS delivers within 24 hours, and the next run reads it |
| A Bedrock day has `coverage` 0 | No invocation logs for it (logging was off, or the calls were in a region not in `--regions`): its cost stays with its caller, unsplit |
| The Bedrock log source fails with access denied | The log group or region isn't the one added: `set-gateway-source --aws-bedrock-logs cloudwatch:<group> --regions <list>` |
| `aws-bedrock` refused by the Azure or GCP script | Bedrock is AWS only: install it with `setup-ai-exporter.sh` |
| `waiting for the Key Vault permission to take effect` (Azure) | Normal on a new install: the new role reaches Key Vault within a few minutes |
| `the build account's new role is not active yet ... trying again` (GCP) | Normal on a new install: Google applies a new role within a few minutes, and the installer waits for it |
| `the image build failed: see Cloud Build's history` (GCP) | The job's image is built by the stack's own account `<stack>-build@<project>.iam.gserviceaccount.com` with `roles/cloudbuild.builds.builder`. Cloud Build's own error is printed above the message; check billing is on and that no organization policy blocks Cloud Build, then run the same command again (a failed install can be run again) |
| `waiting for the new service account to reach IAM` (GCP) | Normal right after a new install: IAM takes up to a minute to see a new service account |
| `Cloud Monitoring answered: ...` during a GCP install | Google's reason for refusing the alert, usually an API still being enabled: run the install again in a minute |
