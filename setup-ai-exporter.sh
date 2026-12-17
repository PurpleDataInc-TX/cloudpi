#!/bin/bash
# =============================================================================
# CloudPi - AI billing exporter setup
# =============================================================================
# Installs the AI billing exporter in YOUR AWS account: one Lambda that collects Anthropic (Claude) and OpenAI cost and
# usage every day, converts it to FOCUS 1.5 and writes it to an S3 bucket you already have. See AI-BILLING-EXPORTER.md.
#
#   ./setup-ai-exporter.sh install --release ai-exporter-0.5.0 --bucket acme-billing
#   ./setup-ai-exporter.sh add-gateway-source --logs s3://acme-llm-logs/gateway-logs
#   ./setup-ai-exporter.sh upgrade ai-exporter-0.4.1
#   ./setup-ai-exporter.sh set-key openai        # store a new admin key (key rotation)
#   ./setup-ai-exporter.sh run-now               # start today's run now
#   ./setup-ai-exporter.sh status
#   ./setup-ai-exporter.sh uninstall [--delete-data]
#
# A release is a GitHub Release of the cloudpi repository. Its files (ai-exporter-manifest.json, the template and the
# Lambda zip) are downloaded into ./ai-exporter/<tag> and checked against the SHA-256s in the manifest before use.
# That catches a damaged download. The SHA-256s come from the same release, so to also guard against a changed
# release, pass --expect-sha256 and --expect-template-sha256 obtained from CloudPi through another channel.
# Admin keys and the CloudPi external id are passed to AWS only through private temporary files: never on a command
# line, never in a log, never in the state file. The keys are read from a hidden prompt (or ANTHROPIC_ADMIN_KEY /
# OPENAI_ADMIN_KEY). Each stack has its own state file (.cloudpi-ai-exporter.<stack>.state, ids only).
# Needs: the AWS CLI signed in to the account that will host the exporter, curl, sha256sum (or shasum).
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_ROOT="${AI_EXPORTER_DIR:-$SCRIPT_DIR/ai-exporter}"
STATE_FILE=""  # one per stack, set in main once --stack is known
RELEASE_BASE="${AI_EXPORTER_RELEASE_BASE:-https://github.com/PurpleDataInc-TX/cloudpi/releases/download}"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }
log_step() { echo -e "${BLUE}[STEP]${NC} $1"; }
log_done() {  # log_done <what was done> <what a dry run would do>: a dry run never claims a change
    if $DRY_RUN; then log_info "(dry run) would $2"; else log_info "$1"; fi
}
log_dry_run_end() { log_info "dry run finished: nothing was changed. Run the same command without --dry-run to apply it."; }
die() { log_error "$1"; exit 1; }
usage_error() { log_error "$1"; echo "Run ./setup-ai-exporter.sh --help for the options." >&2; exit 2; }

DRY_RUN=false ASSUME_YES=false DELETE_DATA=false
STACK="cloudpi-ai-exporter" REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}" RELEASE="" PROVIDERS="anthropic,openai"
BACKFILL=2 REQUESTER_MODE="full" SCHEDULE="cron(0 6 * * ? *)" ALARM_EMAIL="" CLOUDPI_ACCOUNT="" CLOUDPI_EXTERNAL_ID=""
CODE_BUCKET="" OUTPUT_BUCKET_NAME="" OUTPUT_PREFIX="ai-billing" PREFIX_GIVEN="" POSITIONAL="" REGION_FLAG="" EXPECT_SHA="" EXPECT_TEMPLATE_SHA=""
BUCKET_KMS="" NEW_STACK=true
ACCOUNT="" ZIP_SHA="" ZIP_PATH="" TEMPLATE_PATH="" WORKDIR=""
ANTHROPIC_KEY="" OPENAI_KEY=""
BEDROCK_CUR="" BEDROCK_FULL=false BEDROCK_PAYER="" BR_BUCKET="" BR_PREFIX=""   # the customer's own Bedrock export
trap '[ -z "$WORKDIR" ] || rm -rf "$WORKDIR"' EXIT

# Reads change nothing and always run. Anything that changes AWS goes through `mutate`, which a dry run only prints
# (with the CloudPi external id masked).
query() { "$@"; }
mutate() {
    if $DRY_RUN; then
        local shown="$*"
        [ -z "$CLOUDPI_EXTERNAL_ID" ] || shown="${shown//"$CLOUDPI_EXTERNAL_ID"/***}"
        echo "  (dry run) $shown"
        return 0
    fi
    "$@"
}

usage() {
    cat <<'EOF'
Usage: ./setup-ai-exporter.sh <command> [options]

Commands
  install            deploy the exporter (Lambda, daily schedule, secrets) and store the admin keys; writes to your own bucket
  upgrade <tag>      move the Lambda to another release; settings and keys stay as they are
  set-key <provider> store a new admin key for anthropic or openai (key rotation)
  run-now            start a run now instead of waiting for the daily schedule
  status             the stack's status and the newest run log
  uninstall          delete the stack; the bucket and its FOCUS files are kept

Install options
  --release <tag>              REQUIRED. GitHub Release of cloudpi to install, for example ai-exporter-0.4.0
  --bucket <name>              your existing S3 bucket for the FOCUS files, in this account and region (asked for if left
                               out). The script never creates a bucket, changes its settings or deletes it
  --providers <list>           any of anthropic, openai, aws-bedrock, comma-separated (default anthropic,openai)
  --aws-bedrock-cur s3://<bucket>/<prefix>/<export name>
                               with aws-bedrock: REQUIRED (asked for if left out). Your Bedrock-only CUR 2.0 data export,
                               which you create once with the AWS CLI (see AI-BILLING-EXPORTER.md); the exporter only
                               reads it. The script never creates or changes an export
  --aws-bedrock-full-cur       with aws-bedrock: the location is your whole CUR 2.0 export, not a Bedrock-only one
  --aws-bedrock-billing-account <id>
                               with aws-bedrock: the AWS account whose bill the export is (optional; a check)
  --region <region>            AWS region (default: AWS_REGION or the AWS CLI's region)
  --stack <name>               CloudFormation stack name (default cloudpi-ai-exporter)
  --backfill-months <n>        whole months before this one to collect once (default 2: 3 months with this one)
  --requester-mode <mode>      full (user ids, names, e-mails; default; CloudPi needs it) or hashed
  --schedule <expression>      daily schedule, UTC (default "cron(0 6 * * ? *)")
  --alarm-email <address>      e-mail told when a run fails
  --output-prefix <prefix>     folder in that bucket (default ai-billing)
  --code-bucket <name>         another existing bucket for the Lambda zip (default: the same bucket, in ai-exporter/)
  --bucket-kms-key-arn <arn>   the bucket's own KMS key, if it has one (found by itself when you may read it)
  --cloudpi-account-id <id>    CloudPi's AWS account: creates the read-only role CloudPi uses to read the files
  --cloudpi-external-id <id>   required with --cloudpi-account-id
  --expect-sha256 <sha256>     install/upgrade only a zip with this SHA-256 (from CloudPi, through another channel)
  --expect-template-sha256 <sha256>
                               install/upgrade only a template with this SHA-256 (use both pins together)

Gateway sources (split each bill line per team / user by LLM-gateway logs; see AI-BILLING-EXPORTER.md)
  add-gateway-source     read a gateway's logs: --logs s3://<bucket>/<folder> (LiteLLM's s3_bucket_name and s3_path)
                         It is a LiteLLM source that splits every OpenAI and Anthropic bill line. Only if you need it:
                           --name <name>   for a second gateway (default: the type)
                           --type litellm|langfuse|cloudpi_record
                           a narrower scope, one per provider (needed with two gateways):
                             --openai-projects <ids> | --openai-keys <ids> | --openai-all
                             --anthropic-workspaces <ids> | --anthropic-keys <ids> | --anthropic-all
                         optional: --kms-key-arn <arn> (an SSE-KMS log bucket), --no-person-ids <ids>
                         --type langfuse (a Langfuse AI Gateway's Blob Storage export, JSONL): the folder is the
                         export's prefix and project id (<prefix>/<project id>), and every LLM connection that bills
                         directly to OpenAI or Anthropic:
                           --connection <connection name>=openai|anthropic   (repeat it for each connection)
                         optional: --agent-key <key metadata field naming the agent> (default agent),
                         --slice-keys <key metadata fields to keep, comma-separated> (default all)
                         Amazon Bedrock (needs --providers ...,aws-bedrock): its model invocation logs, from
                           --aws-bedrock-logs cloudwatch:<log group> --regions <list>   (CloudWatch Logs, one group name
                                                                                     in every Region listed)
                           --aws-bedrock-logs s3://<bucket>/<prefix> [--regions <list>] (the S3 delivery)
                         optional: --aws-bedrock-accounts <usage account ids> (only their calls; default all),
                         --slice-keys <requestMetadata keys that slice the cost> (default team,user,project,agent)
  set-gateway-source     the same options: replace a source's settings (its scope stays unless you give one)
  remove-gateway-source  [--name <name>]: stop reading it and remove its read access
  add-account-map        --source <name> --provider anthropic|openai --account <workspace or project id>
                         (Bedrock needs none: its logs name the AWS account)
                         and --model-id / --api-base / --key-alias (LiteLLM) or --connection <name> (Langfuse):
                         which gateway calls belong to which account
  list-gateway-sources   the sources and account map of this install
  These change only the gateway settings of the stack (the same template and code), and keep the other settings.

General options
  --dry-run                   print what would change, change nothing
  --yes                        do not ask (uninstall)
  --delete-data                uninstall: also delete the bucket, only if an older release created it for this stack
  -h, --help

Admin keys: the script asks for them with a hidden prompt. Without a terminal, set ANTHROPIC_ADMIN_KEY and/or
OPENAI_ADMIN_KEY in the environment instead.
EOF
}

# -- small helpers ---------------------------------------------------------------------------------------------------
need_tool() { command -v "$1" > /dev/null 2>&1 || die "$1 is not installed or not on the PATH"; }
sha256_of() {
    if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
json_field() {  # json_field <file> <key>: a string value from the flat manifest.json
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$1" | head -n 1
}
download() {  # download <url> <target>
    local url="$1" target="$2" tmp
    tmp="$(mktemp "$target.XXXXXX")"
    if ! curl -fsSL --retry 3 --retry-delay 2 -o "$tmp" "$url"; then
        rm -f "$tmp"
        die "could not download $url (is that release published?)"
    fi
    mv -f "$tmp" "$target"
}
check_value() {  # check_value <flag> <value> <regex> <what>
    [[ "$2" =~ $3 ]] || usage_error "$1 must be $4 (got '$2')"
}
need_value() {  # need_value <flag> <next argument...>: the flag must be followed by a value that is not another flag
    [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != --* ]] || usage_error "$1 needs a value"
}
json_escape() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }
private_file() {  # private_file <name>: a new file only this user can read, inside $WORKDIR (removed on any exit)
    [ -n "$WORKDIR" ] || die "internal error: no work folder for a private file"
    (umask 077; mktemp "$WORKDIR/$1.XXXXXX")
}
aws_path() {  # a path the AWS CLI can open: on Windows (Git Bash) the CLI is a Windows program
    if command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi
}

# -- release files ---------------------------------------------------------------------------------------------------
# Downloads release <tag> into $WORK_ROOT/<tag> and checks the zip and the template against the manifest's SHA-256s.
fetch_release() {
    local tag="$1" base dir manifest zip_file template_file got want
    [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "release '$tag' is not a valid tag (for example ai-exporter-0.4.0)"
    base="$RELEASE_BASE/$tag"; dir="$WORK_ROOT/$tag"
    mkdir -p "$dir"
    log_info "downloading release $tag from $base"
    download "$base/ai-exporter-manifest.json" "$dir/ai-exporter-manifest.json"
    manifest="$dir/ai-exporter-manifest.json"
    [ "$(json_field "$manifest" tag)" = "$tag" ] || die "the manifest of release $tag names release '$(json_field "$manifest" tag)': the release files do not belong together"
    zip_file="$(json_field "$manifest" zip_file)"; template_file="$(json_field "$manifest" template_file)"
    [[ "$zip_file" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.zip$ ]] || die "the manifest of release $tag has no valid zip_file"
    [[ "$template_file" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.yaml$ ]] || die "the manifest of release $tag has no valid template_file"
    download "$base/$template_file" "$dir/$template_file"
    if [ -f "$dir/$zip_file" ] && [ "$(sha256_of "$dir/$zip_file")" = "$(json_field "$manifest" zip_sha256)" ]; then
        log_info "$zip_file is already here and matches the release"
    else
        log_info "downloading $zip_file (about 40 MB)..."
        download "$base/$zip_file" "$dir/$zip_file"
    fi
    want="$(json_field "$manifest" template_sha256)"; got="$(sha256_of "$dir/$template_file")"
    [ -n "$want" ] && [ "$got" = "$want" ] || die "the template is damaged: its SHA-256 is ${got:0:12}..., the release says ${want:0:12}... (download the release again)"
    want="$(json_field "$manifest" zip_sha256)"; got="$(sha256_of "$dir/$zip_file")"
    [ -n "$want" ] && [ "$got" = "$want" ] || die "the Lambda zip is damaged: its SHA-256 is ${got:0:12}..., the release says ${want:0:12}... (download the release again)"
    if [ -n "$EXPECT_SHA" ] && [ "$got" != "$EXPECT_SHA" ]; then
        die "the release zip (SHA-256 ${got:0:12}...) does not match --expect-sha256 ${EXPECT_SHA:0:12}...: nothing was installed"
    fi
    got="$(sha256_of "$dir/$template_file")"
    if [ -n "$EXPECT_TEMPLATE_SHA" ] && [ "$got" != "$EXPECT_TEMPLATE_SHA" ]; then
        die "the release template (SHA-256 ${got:0:12}...) does not match --expect-template-sha256 ${EXPECT_TEMPLATE_SHA:0:12}...: nothing was installed"
    fi
    ZIP_PATH="$dir/$zip_file"; TEMPLATE_PATH="$dir/$template_file"; ZIP_SHA="$want"; RELEASE="$tag"
    log_info "release $tag verified (zip SHA-256 ${ZIP_SHA:0:12}...)"
}

# -- AWS -------------------------------------------------------------------------------------------------------------
check_aws_identity() {
    local identity
    identity="$(query aws sts get-caller-identity --query Arn --output text)" || die "the AWS CLI is not signed in (run: aws configure, or use an instance role)"
    ACCOUNT="$(query aws sts get-caller-identity --query Account --output text)"
    [ -n "$REGION" ] || REGION="$(aws configure get region 2>/dev/null || true)"
    [ -n "$REGION" ] || die "no region: pass --region or set AWS_REGION"
    log_info "working as $identity, account $ACCOUNT, region $REGION"
}

# The bucket is yours: the script never creates one, changes its settings or deletes it.
choose_bucket() {  # sets OUTPUT_BUCKET_NAME, CODE_BUCKET and NEW_STACK
    local current given="${OUTPUT_BUCKET_NAME:-$GW_BUCKET}"
    current="$(stack_output OutputBucketName)"
    if [ -n "$current" ]; then       # this stack is installed: its bucket, folders and code bucket stay as they are
        NEW_STACK=false
        [ -z "$given" ] || [ "$given" = "$current" ] || die "the stack $STACK already writes to the bucket $current: leave out --bucket, or use --stack <another name> for a second install"
        OUTPUT_BUCKET_NAME="$current"
        CODE_BUCKET="${CODE_BUCKET:-$(stack_param CodeBucket)}"
        [ -n "$PREFIX_GIVEN" ] || OUTPUT_PREFIX="$(stack_param OutputPrefix)"
        [ -n "$CODE_BUCKET" ] && [ -n "$OUTPUT_PREFIX" ] || die "could not read the settings of the stack $STACK in $REGION"
    else
        if [ -z "$given" ]; then
            [ -t 0 ] || usage_error "--bucket <your S3 bucket for the billing files> is required"
            read -r -p "S3 bucket for the billing files (it must exist already): " given
        fi
        check_value --bucket "$given" '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$' "an S3 bucket name (without s3:// or a folder)"
        OUTPUT_BUCKET_NAME="$given"
        CODE_BUCKET="${CODE_BUCKET:-$given}"
    fi
    check_bucket "$OUTPUT_BUCKET_NAME"
    [ "$CODE_BUCKET" = "$OUTPUT_BUCKET_NAME" ] || check_bucket "$CODE_BUCKET"
    find_bucket_key
    if $NEW_STACK && [ -n "$(first_file "$OUTPUT_BUCKET_NAME" "$OUTPUT_PREFIX/")" ]; then
        log_warn "s3://$OUTPUT_BUCKET_NAME/$OUTPUT_PREFIX/ already has files. That is fine when you reinstall; if another exporter writes there, stop and pass --output-prefix <another folder>"
    fi
}

check_bucket() {  # check_bucket <bucket>: it exists, you may use it, and it is in this region (Lambda needs that)
    local where
    query aws s3api head-bucket --bucket "$1" --region "$REGION" > /dev/null 2>&1 \
        || die "cannot use the bucket $1 from $REGION: it must exist already, in that region, and your AWS user must be allowed to use it. Nothing was deployed"
    where="$(query aws s3api get-bucket-location --bucket "$1" --region "$REGION" --query LocationConstraint --output text 2>/dev/null || true)"
    case "$where" in None) where="us-east-1" ;; EU) where="eu-west-1" ;; esac
    [ -z "$where" ] || [ "$where" = "$REGION" ] \
        || die "the bucket $1 is in $where, but the exporter is being installed in $REGION: use --region $where, or a bucket in $REGION. Nothing was deployed"
}

find_bucket_key() {  # an SSE-KMS bucket with its own key: the exporter's role needs that key too
    local algorithm="" id=""
    if [ -z "$BUCKET_KMS" ]; then
        read -r algorithm id <<< "$(query aws s3api get-bucket-encryption --bucket "$OUTPUT_BUCKET_NAME" --region "$REGION" \
            --query "ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.[SSEAlgorithm,KMSMasterKeyID]" --output text 2>/dev/null || true)" || true
        case "$algorithm:$id" in
            aws:kms*:arn:*:key/*) BUCKET_KMS="$id" ;;
            aws:kms*:|aws:kms*:None|aws:kms*:*alias/aws/s3) ;;       # the AWS-managed key needs no grant in this account
            aws:kms*:*alias/*) log_warn "the bucket is encrypted with the KMS key $id: pass its ARN with --bucket-kms-key-arn, or the exporter cannot write" ;;
            aws:kms*) BUCKET_KMS="arn:aws:kms:$REGION:$ACCOUNT:key/$id" ;;
        esac
    fi
    [ -z "$BUCKET_KMS" ] || check_value --bucket-kms-key-arn "$BUCKET_KMS" '^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$' "a KMS key ARN (arn:aws:kms:<region>:<account>:key/<id>)"
}

first_file() {  # first_file <bucket> <prefix>: one key under it; empty when there is none or it cannot be listed
    local key
    key="$(query aws s3api list-objects-v2 --bucket "$1" --prefix "$2" --region "$REGION" --max-items 1 \
        --query "Contents[0].Key" --output text 2>/dev/null | head -n 1 || true)"
    [ "$key" = "None" ] || echo "$key"
}

code_key() { echo "ai-exporter/bundle-$ZIP_SHA.zip"; }

upload_zip() {
    local key; key="$(code_key)"
    if query aws s3api head-object --bucket "$CODE_BUCKET" --key "$key" --region "$REGION" > /dev/null 2>&1; then
        log_info "$key is already in the bucket $CODE_BUCKET: not uploaded again"
    else
        mutate aws s3 cp "$ZIP_PATH" "s3://$CODE_BUCKET/$key" --region "$REGION"
    fi
}

deploy_stack() {  # deploy_stack <Key=Value...>: parameters go through a private file, never on the command line
    log_step "deploying stack $STACK"
    local params_file p first=true shown
    for p in "$@"; do
        [[ "$p" != *[[:cntrl:]]* ]] || die "the setting '${p%%=*}' contains a line break or another control character"
    done
    params_file="$(private_file ai-exporter-params)"
    { printf '['; for p in "$@"; do $first || printf ','; first=false; printf '"%s"' "$(json_escape "$p")"; done; printf ']\n'; } > "$params_file"
    if $DRY_RUN; then
        for p in "$@"; do
            shown="$p"; [ -z "$CLOUDPI_EXTERNAL_ID" ] || shown="${shown//"$CLOUDPI_EXTERNAL_ID"/***}"
            echo "  (dry run)   parameter $shown"
        done
    fi
    mutate aws cloudformation deploy --template-file "$TEMPLATE_PATH" --stack-name "$STACK" --region "$REGION" \
        --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset --parameter-overrides "file://$(aws_path "$params_file")" \
        || { rm -f "$params_file"; die "the stack deploy failed: see the stack $STACK in the CloudFormation console"; }
    rm -f "$params_file"
}

stack_output() {  # stack_output <OutputKey>: empty when the stack or the output does not exist
    local value
    value="$(query aws cloudformation describe-stacks --stack-name "$STACK" --region "$REGION" \
        --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null)" || return 0
    [ "$value" = "None" ] || echo "$value"
}

stack_param() {  # stack_param <ParameterKey>: a setting of the installed stack; empty when the stack has none by that name
    local value
    value="$(query aws cloudformation describe-stacks --stack-name "$STACK" --region "$REGION" \
        --query "Stacks[0].Parameters[?ParameterKey=='$1'].ParameterValue" --output text)" || return 1
    [ "$value" = "None" ] || echo "$value"
}

# -- admin keys ------------------------------------------------------------------------------------------------------
provider_on() { [[ ",$PROVIDERS," == *",$1,"* ]]; }

read_key() {  # read_key <provider>: prints the key; from the environment, else a hidden prompt
    local provider="$1" var label key=""
    if [ "$provider" = "anthropic" ]; then var="ANTHROPIC_ADMIN_KEY"; label="Anthropic Admin API key"; else var="OPENAI_ADMIN_KEY"; label="OpenAI Admin API key"; fi
    key="${!var:-}"
    if [ -z "$key" ]; then
        [ -t 0 ] || die "no $label: set $var in the environment, or run this in a terminal to be asked for it"
        read -r -s -p "$label: " key; echo >&2
    fi
    [ -n "$key" ] || die "the $label is empty"
    [[ "$key" =~ ^[A-Za-z0-9_-]+$ ]] || die "the $label has unexpected characters (spaces or line breaks?)"
    if [ "$provider" = "anthropic" ] && [[ "$key" != sk-ant-admin* ]]; then
        log_warn "the Anthropic key does not start with sk-ant-admin: usage and cost reports need an Admin API key" >&2
    fi
    if [ "$provider" = "openai" ] && [[ "$key" != sk-admin-* ]]; then
        log_warn "the OpenAI key does not start with sk-admin-: usage and cost reports need an Admin key" >&2
    fi
    echo "$key"
}

store_key() {  # store_key <provider> <key>: through a private temporary file, never on a command line
    local provider="$1" key="$2" output arn tmp
    [ -n "$key" ] || die "refusing to store an empty $provider admin key"
    if [ "$provider" = "anthropic" ]; then output="AnthropicSecretArn"; else output="OpenAISecretArn"; fi
    arn="$(stack_output "$output")"
    if [ -z "$arn" ]; then
        $DRY_RUN && { log_done "" "store the $provider admin key in the stack's secret"; return 0; }
        die "the stack has no $provider secret (is $provider turned on? see --providers)"
    fi
    tmp="$(private_file ai-exporter-key)"
    printf '%s' "$key" > "$tmp"
    mutate aws secretsmanager put-secret-value --secret-id "$arn" --secret-string "file://$(aws_path "$tmp")" --region "$REGION" > /dev/null || { rm -f "$tmp"; die "could not store the $provider admin key"; }
    rm -f "$tmp"
    log_done "$provider admin key stored in Secrets Manager" "store the $provider admin key in Secrets Manager"
}

# -- state -----------------------------------------------------------------------------------------------------------
save_state() {  # ids and names only, never a key; the gateway sources (GW_ lines) are kept as they are
    $DRY_RUN && return 0
    local gateway=""
    [ ! -f "$STATE_FILE" ] || gateway="$(grep '^GW_' "$STATE_FILE" || true)"
    local bedrock=""   # the export's location: this run's, else the one saved (an upgrade does not know it)
    if [ -n "$BEDROCK_CUR" ]; then
        bedrock="$(printf '%s\n' "BEDROCK_CUR=$BEDROCK_CUR" "BEDROCK_FULL=$BEDROCK_FULL" "BEDROCK_PAYER=$BEDROCK_PAYER")"
    elif [ -f "$STATE_FILE" ]; then
        bedrock="$(grep '^BEDROCK_' "$STATE_FILE" || true)"
    fi
    (umask 077; { printf '%s\n' "STACK=$STACK" "REGION=$REGION" "RELEASE=$RELEASE" "CODE_BUCKET=$CODE_BUCKET" \
        "PROVIDERS=$PROVIDERS"; [ -z "$bedrock" ] || printf '%s\n' "$bedrock"
        [ -z "$gateway" ] || printf '%s\n' "$gateway"; } > "$STATE_FILE")
}
state_get() { sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1; }
load_state() {
    [ -f "$STATE_FILE" ] || die "no install found for stack $STACK ($STATE_FILE is missing): run ./setup-ai-exporter.sh install first, or pass --stack <name>"
    local saved_region; saved_region="$(state_get REGION)"
    if [ -n "$REGION_FLAG" ] && [ "$REGION_FLAG" != "$saved_region" ]; then
        die "the stack $STACK is installed in region $saved_region, not $REGION_FLAG"
    fi
    STACK="$(state_get STACK)"; REGION="$saved_region"; RELEASE="$(state_get RELEASE)"
    CODE_BUCKET="$(state_get CODE_BUCKET)"; PROVIDERS="$(state_get PROVIDERS)"
}

show_plan() {  # a dry run of today's plan: which provider-months the next run would collect
    local fn out
    fn="$(stack_output FunctionName)"
    [ -n "$fn" ] || { $DRY_RUN && return 0; die "the stack has no function output"; }
    out="$WORKDIR/plan.json"
    # `aws lambda invoke` succeeds even when the function crashes: the crash is only in FunctionError and the payload.
    local function_error
    function_error="$(query aws lambda invoke --function-name "$fn" --payload '{"mode": "plan", "dry_run": true}' \
        --cli-binary-format raw-in-base64-out --region "$REGION" --query FunctionError --output text "$out")" \
        || die "the dry run of the exporter could not be started"
    if [ -n "$function_error" ] && [ "$function_error" != "None" ]; then
        log_error "the exporter's dry run failed ($function_error):"
        cat "$out" >&2; echo >&2
        die "fix the problem above (see also the function's CloudWatch logs), then run the install again"
    fi
    log_info "the next run will collect:"
    cat "$out"; echo
}

# -- gateway sources (spec 147 Phase 7a) -----------------------------------------------------------------------------
# Each source's settings are kept in the stack's state file, written by this script only (so no JSON parser is
# needed): GW_SOURCE_<name>=<its JSON>, GW_BUCKET_ / GW_PREFIX_ / GW_KMS_<name>, GW_SCOPE_<name>_<provider> for the
# overlap check, and GW_MAP=<one account-map entry> lines. The stack's six gateway parameters are made from them.
GW_LOGS="" GW_NAME="" GW_TYPE="" GW_BUCKET="" GW_PREFIX="" GW_KMS="" GW_NO_PERSON=""
ANT_WS="" ANT_KEYS="" ANT_ALL=false OAI_PROJ="" OAI_KEYS="" OAI_ALL=false
MAP_SOURCE="" MAP_PROVIDER="" MAP_ACCOUNT="" MAP_MODEL="" MAP_API="" MAP_KEY_ALIAS=""
GW_CONNECTIONS="" GW_AGENT_KEY="" GW_SLICE_KEYS=""
GW_BEDROCK_LOGS="" GW_REGIONS="" BR_ACCOUNTS=""   # a Bedrock invocation-log source
GW_ID_LIST='^[A-Za-z0-9_.:-]+(,[A-Za-z0-9_.:-]+)*$'

json_list() {  # json_list a,b,c -> ["a","b","c"]
    local out="" item IFS=','
    for item in $1; do out+="${out:+,}\"$(json_escape "$item")\""; done
    printf '[%s]' "$out"
}

GW_CONN_NAME='^[A-Za-z0-9_.:-]{1,128}$'
gw_langfuse_json() {  # gw_langfuse_json: a langfuse source's own block, from --connection, --agent-key, --slice-keys
    [ -n "$GW_CONNECTIONS" ] || usage_error "--connection <LLM connection name>=openai|anthropic is required for --type langfuse: every Langfuse connection that bills directly to OpenAI or Anthropic (repeat it for each)"
    local conns="" seen="," item name provider items
    IFS=',' read -r -a items <<< "$GW_CONNECTIONS"
    for item in "${items[@]}"; do
        name="${item%=*}"; provider="${item##*=}"
        [[ "$item" == *=* && "$provider" =~ ^(openai|anthropic)$ ]] \
            || usage_error "--connection must be <connection name>=openai or <connection name>=anthropic (got '$item')"
        check_value --connection "$name" "$GW_CONN_NAME" "a Langfuse LLM connection name (letters, digits, '_', '.', ':', '-')"
        [[ "$seen" != *",$name,"* ]] || usage_error "--connection $name is given twice"
        seen+="$name,"
        conns+="${conns:+,}\"$name\":\"$provider\""
    done
    local out="{\"connections\":{$conns}"
    if [ -n "$GW_AGENT_KEY" ]; then
        check_value --agent-key "$GW_AGENT_KEY" '^[A-Za-z0-9_.-]{1,128}$' "a key metadata field name"
        out+=",\"agent_key\":\"$GW_AGENT_KEY\""
    fi
    if [ -n "$GW_SLICE_KEYS" ]; then
        check_value --slice-keys "$GW_SLICE_KEYS" '^[A-Za-z0-9_.-]+(,[A-Za-z0-9_.-]+)*$' "a comma-separated list of key metadata field names"
        out+=",\"slice_keys\":$(json_list "$GW_SLICE_KEYS")"
    fi
    printf '%s}' "$out"
}

gw_scope_rule() {  # gw_scope_rule <provider> <ids for workspaces/projects> <key ids> <all?>: prints kind:ids, or ""
    local provider="$1" accounts="$2" keys="$3" all="$4" kinds=0
    [ -z "$accounts" ] || kinds=$((kinds + 1)); [ -z "$keys" ] || kinds=$((kinds + 1)); ! $all || kinds=$((kinds + 1))
    [ "$kinds" -le 1 ] || usage_error "give one scope for $provider: its workspaces / projects, its API keys, or all"
    [ -z "$accounts" ] || { check_value "--$provider scope" "$accounts" "$GW_ID_LIST" "a comma-separated list of ids"; echo "acc:$accounts"; return; }
    [ -z "$keys" ] || { check_value "--$provider-keys" "$keys" "$GW_ID_LIST" "a comma-separated list of ids"; echo "keys:$keys"; return; }
    ! $all || echo "all"
}

gw_scope_json() {  # gw_scope_json <provider> <rule>
    local provider="$1" rule="$2" accounts="workspaces"
    [ "$provider" = "anthropic" ] || accounts="projects"
    case "$rule" in
        all) printf '"%s":"all"' "$provider" ;;
        acc:*) printf '"%s":{"%s":%s}' "$provider" "$accounts" "$(json_list "${rule#acc:}")" ;;
        keys:*) printf '"%s":{"api_keys":%s}' "$provider" "$(json_list "${rule#keys:}")" ;;
    esac
}

gw_overlaps() {  # gw_overlaps <rule a> <rule b>: true when two scopes of one provider share a bill line
    local a="$1" b="$2" x
    [ "$a" = "all" ] || [ "$b" = "all" ] && return 0
    # workspaces / projects on one source and API keys on another can't be told apart: a key may belong to that
    # workspace or project, and the bill line would then be split twice (review, 2026-12-04). So they count as overlapping.
    [ "${a%%:*}" = "${b%%:*}" ] || return 0
    local IFS=','
    for x in ${a#*:}; do [[ ",${b#*:}," == *",$x,"* ]] && return 0; done
    return 1
}

gw_get() { sed -n "s/^$2=//p" "$1" | head -n 1; }  # gw_get <state file> <key>
gw_names() { sed -n 's/^GW_SOURCE_\([a-z0-9-]*\)=.*/\1/p' "$1"; }
gw_drop() {  # gw_drop <state file> <name> [keep-map]: forget a source and (unless keep-map) its account-map entries
    local tmp map_rule="^GW_MAP={\"source\":\"$2\","
    [ "${3:-}" != keep-map ] || map_rule="^GW_SOURCE_$2="   # a pattern already dropped: every GW_MAP line stays
    tmp="$(private_file ai-exporter-state)"
    grep -v -e "^GW_SOURCE_$2=" -e "^GW_BUCKET_$2=" -e "^GW_PREFIX_$2=" -e "^GW_KMS_$2=" -e "^GW_SCOPE_$2_" \
        -e "^GW_LOGARNS_$2=" -e "^GW_LOGGROUP_$2=" -e "^GW_REGIONS_$2=" \
        -e "$map_rule" "$1" > "$tmp" || true
    cat "$tmp" > "$1"; rm -f "$tmp"
}

gw_stack_params() {  # gw_stack_params <state file>: the gateway stack parameters, as Key=Value lines
    local file="$1" name sources="" buckets="" objects="" prefixes="" kms="" maps="" groups="" b p k g
    for name in $(gw_names "$file"); do
        sources+="${sources:+,}$(gw_get "$file" "GW_SOURCE_$name")"
        g="$(gw_get "$file" "GW_LOGARNS_$name")"; [ -z "$g" ] || groups+="${groups:+,}$g"
        b="$(gw_get "$file" "GW_BUCKET_$name")"; p="$(gw_get "$file" "GW_PREFIX_$name")"; k="$(gw_get "$file" "GW_KMS_$name")"
        [ -n "$b" ] || continue   # a CloudWatch source: no bucket to read
        [[ ",$buckets," == *",arn:aws:s3:::$b,"* ]] || buckets+="${buckets:+,}arn:aws:s3:::$b"
        objects+="${objects:+,}arn:aws:s3:::$b/$p/*"
        [[ ",$prefixes," == *",$p/*,"* ]] || prefixes+="${prefixes:+,}$p/*"
        [ -z "$k" ] || [[ ",$kms," == *",$k,"* ]] || kms+="${kms:+,}$k"
    done
    maps="$(sed -n 's/^GW_MAP=//p' "$file" | paste -sd, -)"
    printf '%s\n' "GatewaySources=[$sources]" "GatewayAccountMap=[$maps]" "GatewayLogBucketArns=$buckets" \
        "GatewayLogObjectArns=$objects" "GatewayLogPrefixes=$prefixes" "GatewayKmsKeyArns=$kms" \
        "AwsBedrockLogGroupArns=$groups"
}

update_gateway_stack() {  # update_gateway_stack <state file>: change only the gateway parameters of the stack
    local file="$1" keys key line params_file first=true out
    keys="$(query aws cloudformation describe-stacks --stack-name "$STACK" --region "$REGION" \
        --query "Stacks[0].Parameters[].ParameterKey" --output text)" || die "the stack $STACK was not found in $REGION"
    [[ " $(echo $keys) " == *" GatewaySources "* ]] \
        || die "the installed release has no gateway support: upgrade it first (./setup-ai-exporter.sh upgrade <a release with gateway sources> --stack $STACK)"
    local new; new="$(gw_stack_params "$file")"  # Key=Value lines (no associative arrays: macOS has bash 3.2)
    new_value() { printf '%s
' "$new" | sed -n "s/^$1=//p"; }
    { [ -z "$(new_value AwsBedrockLogGroupArns)" ] && ! grep -q '^GW_SOURCE_[^=]*={"name":"[^"]*","type":"aws-bedrock"' "$file"; } \
        || [[ " $(echo $keys) " == *" AwsBedrockLogGroupArns "* ]] \
        || die "the installed release cannot read Bedrock's logs: upgrade it first (./setup-ai-exporter.sh upgrade <a release with Bedrock support> --stack $STACK)"
    params_file="$(private_file ai-exporter-params)"
    {
        printf '['
        for key in $keys; do
            $first || printf ','; first=false
            if printf '%s
' "$new" | grep -q "^$key="; then
                printf '{"ParameterKey":"%s","ParameterValue":"%s"}' "$key" "$(json_escape "$(new_value "$key")")"
            else
                printf '{"ParameterKey":"%s","UsePreviousValue":true}' "$key"
            fi
        done
        printf ']\n'
    } > "$params_file"
    if $DRY_RUN; then
        for key in GatewaySources GatewayAccountMap GatewayLogBucketArns GatewayLogObjectArns GatewayLogPrefixes GatewayKmsKeyArns AwsBedrockLogGroupArns; do
            echo "  (dry run)   parameter $key=$(new_value "$key")"
        done
    fi
    log_step "updating the gateway settings of stack $STACK (template, code and other settings unchanged)"
    if ! out="$(mutate aws cloudformation update-stack --stack-name "$STACK" --region "$REGION" --use-previous-template \
        --capabilities CAPABILITY_NAMED_IAM --parameters "file://$(aws_path "$params_file")" 2>&1)"; then
        rm -f "$params_file"
        [[ "$out" == *"No updates are to be performed"* ]] && { log_info "the stack already has these gateway settings"; return 0; }
        die "the stack update failed: $out"
    fi
    rm -f "$params_file"
    [ -z "$out" ] || echo "$out"
    mutate aws cloudformation wait stack-update-complete --stack-name "$STACK" --region "$REGION" \
        || die "the stack update did not finish: see the stack $STACK in the CloudFormation console"
}

gw_commit() {  # gw_commit <new state file> <what was done> <what a dry run would do>
    update_gateway_stack "$1"
    if $DRY_RUN; then log_done "" "$3"; log_dry_run_end; return 0; fi
    cat "$1" > "$STATE_FILE"
    log_done "$2" "$3"
    log_info "the next run reads the gateway logs; see ./setup-ai-exporter.sh status --stack $STACK afterwards (gateway coverage)"
}

gw_only_name() {  # the name of the only source; empty when there are none or several
    local names; names="$(gw_names "$STATE_FILE")"
    [ "$(grep -c . <<< "$names")" -ne 1 ] || echo "$names"
}

cmd_gateway_source() {  # add-gateway-source / set-gateway-source
    local mode="$1"
    load_state
    if [ -n "$GW_LOGS" ]; then   # --logs s3://bucket/folder is --bucket and --prefix in one
        [ -z "$GW_BUCKET$GW_PREFIX" ] || usage_error "give --logs, or --bucket and --prefix, not both"
        [[ "$GW_LOGS" =~ ^s3://([^/]+)/(.*[^/])/*$ ]] || usage_error "--logs must be s3://<bucket>/<folder> (got '$GW_LOGS'): the folder is LiteLLM's s3_path"
        GW_BUCKET="${BASH_REMATCH[1]}"; GW_PREFIX="${BASH_REMATCH[2]}"
    fi
    [ "$mode" = add ] || GW_NAME="${GW_NAME:-$(gw_only_name)}"
    [ "$GW_TYPE" != bedrock ] || GW_TYPE=aws-bedrock   # the AWS service's own name, accepted too
    local saved_type=""
    [ "$mode" = add ] || [ -z "$GW_NAME" ] \
        || saved_type="$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
    if [ "$saved_type" = aws-bedrock ] && [ -z "$GW_BEDROCK_LOGS" ]; then   # set: the logs stay where they are
        local saved_group; saved_group="$(gw_get "$STATE_FILE" "GW_LOGGROUP_$GW_NAME")"
        if [ -n "$saved_group" ]; then GW_BEDROCK_LOGS="cloudwatch:$saved_group"
        else GW_BEDROCK_LOGS="s3://$(gw_get "$STATE_FILE" "GW_BUCKET_$GW_NAME")/$(gw_get "$STATE_FILE" "GW_PREFIX_$GW_NAME")"; fi
    fi
    if [ -n "$GW_BEDROCK_LOGS" ]; then
        [ -z "$saved_type" ] || [ "$saved_type" = aws-bedrock ] \
            || die "the gateway source $GW_NAME is a $saved_type source, not a Bedrock source: give --name <its name> to change a Bedrock source, or add-gateway-source to add one"
        [ -z "$GW_TYPE" ] || [ "$GW_TYPE" = aws-bedrock ] || usage_error "--aws-bedrock-logs is an aws-bedrock source: leave out --type $GW_TYPE (or give --type aws-bedrock)"
        [ -z "$GW_LOGS$GW_BUCKET$GW_PREFIX" ] || usage_error "give --aws-bedrock-logs alone, not with --logs, --bucket or --prefix"
        gw_bedrock "$mode"; return
    fi
    [ -z "$GW_REGIONS$BR_ACCOUNTS" ] || usage_error "--regions and --aws-bedrock-accounts are for Bedrock logs (--aws-bedrock-logs)"
    [ "$GW_TYPE" != aws-bedrock ] || usage_error "--aws-bedrock-logs cloudwatch:<log group> or s3://<bucket>/<prefix> is required for an aws-bedrock source"
    if [ -z "$GW_TYPE" ]; then
        GW_TYPE="litellm"; [ -z "$GW_CONNECTIONS" ] || GW_TYPE="langfuse"
        [ "$mode" = add ] || [ -z "$GW_NAME" ] \
            || GW_TYPE="$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
    fi
    if [ "$mode" = add ] && [ -z "$GW_NAME" ]; then
        GW_NAME="${GW_TYPE//_/-}"
        [ -z "$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME")" ] \
            || die "there is a gateway source $GW_NAME already: use set-gateway-source to change it, or --name <another name> to add a second one"
    fi
    [ -n "$GW_NAME" ] || usage_error "--name <name> is required: there is no source yet, or more than one (see list-gateway-sources)"
    check_value --name "$GW_NAME" '^[a-z0-9][a-z0-9-]{0,39}$' "lower-case letters, digits and '-', at most 40 characters"
    [[ "$GW_TYPE" =~ ^(litellm|langfuse|cloudpi_record)$ ]] || usage_error "--type must be litellm, langfuse or cloudpi_record (got '$GW_TYPE')"
    local lf_json=""
    if [ "$GW_TYPE" = langfuse ]; then
        [ -n "$GW_PREFIX" ] || usage_error "--prefix <export prefix>/<Langfuse project id> is required for --type langfuse"
        lf_json="$(gw_langfuse_json)" || exit $?
    else
        [ -z "$GW_CONNECTIONS$GW_AGENT_KEY$GW_SLICE_KEYS" ] || usage_error "--connection, --agent-key and --slice-keys are for --type langfuse only"
    fi
    [ -n "$GW_BUCKET" ] || usage_error "--logs s3://<bucket>/<folder> is required: where the gateway writes its logs"
    check_value --bucket "$GW_BUCKET" '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$' "an S3 bucket name"
    [ -n "$GW_PREFIX" ] || usage_error "the logs' folder is required (--logs s3://<bucket>/<folder>): LiteLLM's s3_path (the exporter may read only inside it)"
    check_value --prefix "$GW_PREFIX" '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' "a folder like gateway-logs (no leading or trailing /)"
    [ -z "$GW_KMS" ] || check_value --kms-key-arn "$GW_KMS" '^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$' "a KMS key ARN (arn:aws:kms:<region>:<account>:key/<id>)"
    [ -z "$GW_NO_PERSON" ] || check_value --no-person-ids "$GW_NO_PERSON" "$GW_ID_LIST" "a comma-separated list of ids"
    local ant oai
    ant="$(gw_scope_rule anthropic "$ANT_WS" "$ANT_KEYS" "$ANT_ALL")" || exit $?
    oai="$(gw_scope_rule openai "$OAI_PROJ" "$OAI_KEYS" "$OAI_ALL")" || exit $?
    if [ -z "$ant$oai" ] && [ "$mode" = set ]; then   # no scope given: keep the one it has, never widen it silently
        ant="$(gw_get "$STATE_FILE" "GW_SCOPE_${GW_NAME}_anthropic")"; oai="$(gw_get "$STATE_FILE" "GW_SCOPE_${GW_NAME}_openai")"
    elif [ -z "$ant$oai" ]; then                       # every bill line of the providers the logs can name
        ant="all"; oai="all"
        if [ "$GW_TYPE" = langfuse ]; then
            [[ ",$GW_CONNECTIONS," == *"=anthropic,"* ]] || ant=""
            [[ ",$GW_CONNECTIONS," == *"=openai,"* ]] || oai=""
        fi
        log_info "these logs split every bill line of:${oai:+ OpenAI}${ant:+ Anthropic}"
    fi
    local exists; exists="$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME")"
    [ "$mode" = add ] && [ -n "$exists" ] && die "a gateway source $GW_NAME already exists: use set-gateway-source to change it"
    [ "$mode" = set ] && [ -z "$exists" ] && die "there is no gateway source $GW_NAME: use add-gateway-source"
    if [ "$mode" = set ]; then   # an account map matches on its kind's own fields: keep the kind while it has one
        local old_type; old_type="$(printf '%s' "$exists" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
        if [ "$old_type" != "$GW_TYPE" ] && { [ "$old_type" = langfuse ] || [ "$GW_TYPE" = langfuse ]; } \
            && grep -q "^GW_MAP={\"source\":\"$GW_NAME\"," "$STATE_FILE"; then
            die "$GW_NAME has account-map entries for a $old_type source: to make it a $GW_TYPE source, remove it (remove-gateway-source) and add it again"
        fi
    fi
    need_tool aws
    [ -n "$(first_file "$GW_BUCKET" "$GW_PREFIX/")" ] \
        || log_warn "no log files seen at s3://$GW_BUCKET/$GW_PREFIX/ (or you may not list that bucket): check the bucket and folder"
    WORKDIR="$(mktemp -d)"
    local new name other; new="$(private_file ai-exporter-state)"; cat "$STATE_FILE" > "$new"
    gw_drop "$new" "$GW_NAME" keep-map   # changing a source keeps its account map; remove-gateway-source drops it
    if [ "$GW_TYPE" = langfuse ]; then   # keep only the account-map entries of connections still listed, under the same provider (review 2026-12-04)
        local line conn prov kept; kept="$(private_file ai-exporter-state)"
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ "$line" == "GW_MAP={\"source\":\"$GW_NAME\","* ]]; then
                conn="$(printf '%s' "$line" | sed -n 's/.*"connection":"\([^"]*\)".*/\1/p')"
                prov="$(printf '%s' "$line" | sed -n 's/.*"provider":"\([^"]*\)".*/\1/p')"
                if [[ ",$GW_CONNECTIONS," != *",$conn=$prov,"* ]]; then
                    log_warn "the account map entry for connection $conn ($prov) is removed: $GW_NAME no longer lists that connection under $prov" >&2   # not into the state file being written
                    continue
                fi
            fi
            printf '%s\n' "$line"
        done < "$new" > "$kept"
        cat "$kept" > "$new"
    fi
    for name in $(gw_names "$new"); do
        for p in anthropic openai; do
            local mine; [ "$p" = anthropic ] && mine="$ant" || mine="$oai"
            other="$(gw_get "$new" "GW_SCOPE_${name}_$p")"
            [ -z "$mine" ] || [ -z "$other" ] || ! gw_overlaps "$mine" "$other" \
                || die "the $p scope of $GW_NAME would overlap the gateway source $name: a bill line may be split by one gateway only (two sources of one provider also need the same kind of scope: workspaces / projects, or API keys). With two gateways, give each its own scope: --openai-projects / --anthropic-workspaces"
        done
    done
    local scope="" json
    [ -z "$ant" ] || scope+="$(gw_scope_json anthropic "$ant")"
    [ -z "$oai" ] || scope+="${scope:+,}$(gw_scope_json openai "$oai")"
    json="{\"name\":\"$GW_NAME\",\"type\":\"$GW_TYPE\",\"storage\":\"s3\",\"bucket\":\"$GW_BUCKET\",\"prefix\":\"$GW_PREFIX\",\"scope\":{$scope}"
    [ -z "$GW_KMS" ] || json+=",\"kms_key_arn\":\"$GW_KMS\""
    [ -z "$GW_NO_PERSON" ] || json+=",\"no_person_ids\":$(json_list "$GW_NO_PERSON")"
    [ -z "$lf_json" ] || json+=",\"langfuse\":$lf_json"
    json+="}"
    { echo "GW_SOURCE_$GW_NAME=$json"; echo "GW_BUCKET_$GW_NAME=$GW_BUCKET"; echo "GW_PREFIX_$GW_NAME=$GW_PREFIX"
      [ -z "$GW_KMS" ] || echo "GW_KMS_$GW_NAME=$GW_KMS"
      [ -z "$ant" ] || echo "GW_SCOPE_${GW_NAME}_anthropic=$ant"
      [ -z "$oai" ] || echo "GW_SCOPE_${GW_NAME}_openai=$oai"; } >> "$new"
    local done_word="added"; [ "$mode" = add ] || done_word="changed"
    gw_commit "$new" "gateway source $GW_NAME $done_word" "$mode the gateway source $GW_NAME"
}

NEVER_KEYS="request_id,trace_id,session_id,span_id,call_id,run_id,litellm_call_id,litellm_trace_id,litellm_session_id"
json_list_back() {  # json_list_back <source JSON> <key>: a saved ["a","b"] list as a,b (empty when absent)
    printf '%s' "$1" | sed -n "s/.*\"$2\":\[\([^]]*\)\].*/\1/p" | tr -d '"'
}

partition() { case "$1" in us-gov-*) echo aws-us-gov ;; cn-*) echo aws-cn ;; *) echo aws ;; esac; }

gw_bedrock() {  # gw_bedrock add|set: a source of Bedrock model invocation logs (PRD 147 bedrock-design §5.2, §5.8)
    local mode="$1" reader group="" regions_json="" keys_json="" rule="all" bucket="" prefix=""
    provider_on aws-bedrock || die "these logs split the Bedrock bill, which this install does not read: run install again with --providers <yours>,aws-bedrock --aws-bedrock-cur s3://<bucket>/<prefix>/<export name>"
    if [ "$mode" = set ] && [ -n "$GW_NAME" ]; then   # set: what is not given again stays as it is
        local saved saved_rule; saved="$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME")"
        saved_rule="$(gw_get "$STATE_FILE" "GW_SCOPE_${GW_NAME}_aws-bedrock")"
        [ -n "$BR_ACCOUNTS" ] || [[ "$saved_rule" != acc:* ]] || BR_ACCOUNTS="${saved_rule#acc:}"
        [ -n "$GW_SLICE_KEYS" ] || GW_SLICE_KEYS="$(json_list_back "$saved" split_keys)"
        [ -n "$GW_REGIONS" ] || GW_REGIONS="$(json_list_back "$saved" regions)"
        [ -n "$GW_KMS" ] || GW_KMS="$(gw_get "$STATE_FILE" "GW_KMS_$GW_NAME")"
    fi
    [ -z "$ANT_WS$ANT_KEYS$OAI_PROJ$OAI_KEYS$GW_CONNECTIONS$GW_AGENT_KEY$GW_NO_PERSON" ] && ! $ANT_ALL && ! $OAI_ALL \
        || usage_error "an aws-bedrock source may only split aws-bedrock: leave out the --anthropic / --openai scope and the LiteLLM / Langfuse options"
    case "$GW_BEDROCK_LOGS" in
        cloudwatch:*)
            reader=cloudwatch; group="${GW_BEDROCK_LOGS#cloudwatch:}"
            [[ "$group" =~ ^[A-Za-z0-9_./#-]+$ ]] && [ "${#group}" -le 512 ] || usage_error "--aws-bedrock-logs must be cloudwatch:<log group name> (got '$GW_BEDROCK_LOGS')"
            [ -z "$GW_KMS" ] || usage_error "--kms-key-arn is for logs in S3"
            [ -n "$GW_REGIONS" ] || usage_error "--regions <list> is required for CloudWatch logs: every Region whose Bedrock calls are logged (the log group has the same name in each)" ;;
        s3://*)
            reader=s3
            [[ "$GW_BEDROCK_LOGS" =~ ^s3://([a-z0-9][a-z0-9.-]{1,61}[a-z0-9])/([A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*)/*$ ]] \
                || usage_error "--aws-bedrock-logs must be s3://<bucket>/<prefix> (got '$GW_BEDROCK_LOGS'): the S3 delivery of Bedrock's model invocation logging"
            bucket="${BASH_REMATCH[1]}"; prefix="${BASH_REMATCH[2]}"
            [ -z "$GW_KMS" ] || check_value --kms-key-arn "$GW_KMS" '^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$' "a KMS key ARN (arn:aws:kms:<region>:<account>:key/<id>)" ;;
        *) usage_error "--aws-bedrock-logs must be cloudwatch:<log group> or s3://<bucket>/<prefix> (got '$GW_BEDROCK_LOGS')" ;;
    esac
    if [ -n "$GW_REGIONS" ]; then
        check_value --regions "$GW_REGIONS" '^[a-z]{2}(-gov)?-[a-z]+-[0-9](,[a-z]{2}(-gov)?-[a-z]+-[0-9])*$' "a comma-separated list of AWS Regions such as us-east-1,us-west-2"
        regions_json=",\"regions\":$(json_list "$GW_REGIONS")"
    fi
    if [ -n "$BR_ACCOUNTS" ]; then
        check_value --aws-bedrock-accounts "$BR_ACCOUNTS" '^[0-9]{12}(,[0-9]{12})*$' "a comma-separated list of 12-digit AWS account ids"
        rule="acc:$BR_ACCOUNTS"
    fi
    if [ -n "$GW_SLICE_KEYS" ]; then
        check_value --slice-keys "$GW_SLICE_KEYS" '^[A-Za-z0-9_.:-]+(,[A-Za-z0-9_.:-]+)*$' "a comma-separated list of requestMetadata keys"
        local key keys; IFS="," read -r -a keys <<< "$GW_SLICE_KEYS"
        for key in "${keys[@]}"; do   # the exporter's NEVER_KEYS: an id per call would make every call its own slice
            [[ ",$NEVER_KEYS," != *",$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]'),"* ]] \
                || usage_error "--slice-keys must be requestMetadata keys such as team or agent, never a request, trace or session id (got '$key')"
        done
        keys_json=",\"split_keys\":$(json_list "$GW_SLICE_KEYS")"
    fi
    if [ "$mode" = add ] && [ -z "$GW_NAME" ]; then
        GW_NAME=aws-bedrock
        [ -z "$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME")" ] \
            || die "there is a gateway source $GW_NAME already: use set-gateway-source to change it, or --name <another name> to add a second one"
    fi
    [ -n "$GW_NAME" ] || usage_error "--name <name> is required: there is no source yet, or more than one (see list-gateway-sources)"
    check_value --name "$GW_NAME" '^[a-z0-9][a-z0-9-]{0,39}$' "lower-case letters, digits and '-', at most 40 characters"
    local exists; exists="$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME")"
    [ "$mode" = add ] && [ -n "$exists" ] && die "a gateway source $GW_NAME already exists: use set-gateway-source to change it"
    [ "$mode" = set ] && [ -z "$exists" ] && die "there is no gateway source $GW_NAME: use add-gateway-source"
    need_tool aws
    WORKDIR="$(mktemp -d)"
    local new name other; new="$(private_file ai-exporter-state)"; cat "$STATE_FILE" > "$new"
    gw_drop "$new" "$GW_NAME"
    for name in $(gw_names "$new"); do
        other="$(gw_get "$new" "GW_SCOPE_${name}_aws-bedrock")"
        [ -z "$other" ] || ! gw_overlaps "$rule" "$other" \
            || die "the bedrock scope of $GW_NAME would overlap the gateway source $name: a bill line may be split by one source only. Give each its own --aws-bedrock-accounts"
    done
    local scope='"aws-bedrock":"all"' json arns="" r regions
    [ "$rule" = all ] || scope="\"aws-bedrock\":{\"accounts\":$(json_list "$BR_ACCOUNTS")}"
    if [ "$reader" = cloudwatch ]; then
        local account; account="$(query aws sts get-caller-identity --query Account --output text)" || die "the AWS CLI is not signed in"
        IFS=',' read -r -a regions <<< "$GW_REGIONS"
        for r in "${regions[@]}"; do
            arns+="${arns:+,}arn:$(partition "$r"):logs:$r:$account:log-group:$group:*"
        done
        json="{\"name\":\"$GW_NAME\",\"type\":\"aws-bedrock\",\"scope\":{$scope},\"aws-bedrock\":{\"reader\":\"cloudwatch\",\"log_group\":\"$(json_escape "$group")\"$regions_json$keys_json}}"
    else
        [ -n "$(first_file "$bucket" "$prefix/")" ] \
            || log_warn "no log files seen at s3://$bucket/$prefix/ (or you may not list that bucket): check the bucket and folder"
        json="{\"name\":\"$GW_NAME\",\"type\":\"aws-bedrock\",\"storage\":\"s3\",\"bucket\":\"$bucket\",\"prefix\":\"$prefix\",\"scope\":{$scope}"
        [ -z "$GW_KMS" ] || json+=",\"kms_key_arn\":\"$GW_KMS\""
        json+=",\"aws-bedrock\":{\"reader\":\"s3\"$regions_json$keys_json}}"
    fi
    { echo "GW_SOURCE_$GW_NAME=$json"; echo "GW_SCOPE_${GW_NAME}_aws-bedrock=$rule"
      if [ "$reader" = cloudwatch ]; then
          echo "GW_LOGARNS_$GW_NAME=$arns"; echo "GW_LOGGROUP_$GW_NAME=$group"; echo "GW_REGIONS_$GW_NAME=$GW_REGIONS"
      else
          echo "GW_BUCKET_$GW_NAME=$bucket"; echo "GW_PREFIX_$GW_NAME=$prefix"; [ -z "$GW_KMS" ] || echo "GW_KMS_$GW_NAME=$GW_KMS"
      fi; } >> "$new"
    local done_word="added"; [ "$mode" = add ] || done_word="changed"
    gw_commit "$new" "Bedrock log source $GW_NAME $done_word" "$mode the Bedrock log source $GW_NAME"
}

cmd_remove_gateway_source() {
    load_state
    GW_NAME="${GW_NAME:-$(gw_only_name)}"
    [ -n "$GW_NAME" ] || usage_error "--name <name> is required"
    [ -n "$(gw_get "$STATE_FILE" "GW_SOURCE_$GW_NAME")" ] || die "there is no gateway source $GW_NAME (see list-gateway-sources)"
    need_tool aws
    WORKDIR="$(mktemp -d)"
    local new; new="$(private_file ai-exporter-state)"; cat "$STATE_FILE" > "$new"
    gw_drop "$new" "$GW_NAME"
    gw_commit "$new" "gateway source $GW_NAME removed (its logs are no longer read; the read access is removed)" \
        "remove the gateway source $GW_NAME and its read access"
}

cmd_add_account_map() {
    load_state
    [ -n "$(gw_get "$STATE_FILE" "GW_SOURCE_$MAP_SOURCE")" ] || die "--source must name a gateway source (see list-gateway-sources)"
    [ "$MAP_PROVIDER" != aws-bedrock ] || usage_error "aws-bedrock needs no account map: its logs name the AWS account of each call"
    gw_get "$STATE_FILE" "GW_SOURCE_$MAP_SOURCE" | grep -q '^{"name":"[^"]*","type":"aws-bedrock"' \
        && usage_error "$MAP_SOURCE is an aws-bedrock source, which needs no account map: its logs name the AWS account of each call"
    [[ "$MAP_PROVIDER" =~ ^(anthropic|openai)$ ]] || usage_error "--provider must be anthropic or openai"
    [ -n "$MAP_ACCOUNT" ] || usage_error "--account <workspace or project id> is required"
    check_value --account "$MAP_ACCOUNT" '^[A-Za-z0-9_.:-]+$' "a workspace or project id"
    local match="" v kind
    kind="$(gw_get "$STATE_FILE" "GW_SOURCE_$MAP_SOURCE" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
    if [ "$kind" = langfuse ]; then
        [ -z "$MAP_MODEL$MAP_API$MAP_KEY_ALIAS" ] || usage_error "$MAP_SOURCE is a langfuse source: match its calls with --connection <LLM connection name>"
        [ -n "$GW_CONNECTIONS" ] || usage_error "give what to match: --connection <LLM connection name> ($MAP_SOURCE is a langfuse source)"
        check_value --connection "$GW_CONNECTIONS" "$GW_CONN_NAME" "one Langfuse LLM connection name"
        gw_get "$STATE_FILE" "GW_SOURCE_$MAP_SOURCE" | grep -qF "\"$GW_CONNECTIONS\":\"$MAP_PROVIDER\"" \
            || usage_error "--connection $GW_CONNECTIONS is not one of $MAP_SOURCE's connections billing to $MAP_PROVIDER (see list-gateway-sources)"
        match="\"connection\":\"$GW_CONNECTIONS\""
    else
        [ -z "$GW_CONNECTIONS" ] || usage_error "--connection is for a langfuse source: match $MAP_SOURCE's calls with --model-id, --api-base and/or --key-alias"
        for v in "model_id:$MAP_MODEL" "api_base:$MAP_API" "key_alias:$MAP_KEY_ALIAS"; do
            [ -n "${v#*:}" ] || continue
            check_value "--${v%%:*}" "${v#*:}" '^[A-Za-z0-9_.:/=-]+$' "a LiteLLM deployment id, endpoint or key alias"
            match+="${match:+,}\"${v%%:*}\":\"$(json_escape "${v#*:}")\""
        done
        [ -n "$match" ] || usage_error "give what to match: --model-id, --api-base and/or --key-alias"
    fi
    local entry="GW_MAP={\"source\":\"$MAP_SOURCE\",\"provider\":\"$MAP_PROVIDER\",\"account\":\"$MAP_ACCOUNT\",\"match\":{$match}}"
    if grep -qxF -- "$entry" "$STATE_FILE"; then
        log_info "this account map entry is already there; nothing to change"
        return 0
    fi
    need_tool aws
    WORKDIR="$(mktemp -d)"
    local new; new="$(private_file ai-exporter-state)"; cat "$STATE_FILE" > "$new"
    echo "$entry" >> "$new"
    gw_commit "$new" "account map entry added for $MAP_SOURCE" "add an account map entry for $MAP_SOURCE"
}

cmd_list_gateway_sources() {
    load_state
    local name any=false
    for name in $(gw_names "$STATE_FILE"); do
        any=true
        local kind; kind="$(gw_get "$STATE_FILE" "GW_SOURCE_$name" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
        if [ -n "$(gw_get "$STATE_FILE" "GW_LOGGROUP_$name")" ]; then
            echo "$name: $kind logs in CloudWatch $(gw_get "$STATE_FILE" "GW_LOGGROUP_$name") ($(gw_get "$STATE_FILE" "GW_REGIONS_$name"))"
        else
            echo "$name: $kind logs at s3://$(gw_get "$STATE_FILE" "GW_BUCKET_$name")/$(gw_get "$STATE_FILE" "GW_PREFIX_$name")/"
        fi
        echo "    $(gw_get "$STATE_FILE" "GW_SOURCE_$name")"
    done
    $any || { echo "no gateway sources (add one with add-gateway-source)"; return 0; }
    sed -n 's/^GW_MAP=/    account map: /p' "$STATE_FILE"
}

# -- commands --------------------------------------------------------------------------------------------------------
# Releases before 0.5.0 wrote the FOCUS files to <prefix>/org=<id>/; newer ones write to <prefix>/.
writes_org_folder() { [[ "$1" =~ ^ai-exporter-0\.([0-4]\.|5\.0\.dev1$) ]]; }
warn_new_folder() {  # warn_new_folder <release before>: the files move, and CloudPi must be told
    writes_org_folder "$1" && ! writes_org_folder "$RELEASE" || return 0
    log_warn "from this release the FOCUS files go to $OUTPUT_PREFIX/, no longer to $OUTPUT_PREFIX/org=<id>/. Change the folder in CloudPi to $OUTPUT_PREFIX, or its costs stop updating. Months collected before stay in the old folder: see 'Upgrading from a release before 0.5.0' in AI-BILLING-EXPORTER.md"
}

check_providers() {  # --providers: one or more of anthropic, openai, aws-bedrock, each once; the Bedrock options need aws-bedrock
    local item seen="," items
    [ -n "$PROVIDERS" ] || usage_error "--providers must name anthropic, openai and/or aws-bedrock"
    IFS=',' read -r -a items <<< "$PROVIDERS"
    for item in "${items[@]}"; do
        [[ "$item" =~ ^(anthropic|openai|aws-bedrock)$ ]] || usage_error "--providers must be anthropic, openai and/or aws-bedrock, comma-separated (got '$PROVIDERS')"
        [[ "$seen" != *",$item,"* ]] || usage_error "--providers names $item twice"
        seen+="$item,"
    done
    if ! provider_on aws-bedrock; then
        [ -z "$BEDROCK_CUR$BEDROCK_PAYER" ] && ! $BEDROCK_FULL \
            || usage_error "--aws-bedrock-cur, --aws-bedrock-full-cur and --aws-bedrock-billing-account are for Bedrock: add aws-bedrock to --providers"
        return 0
    fi
    if [ -z "$BEDROCK_CUR" ] && [ -f "$STATE_FILE" ]; then   # installing again: the export it reads already
        BEDROCK_CUR="$(state_get BEDROCK_CUR)"
        if [ -n "$BEDROCK_CUR" ]; then
            [ "$(state_get BEDROCK_FULL)" != true ] || BEDROCK_FULL=true
            BEDROCK_PAYER="${BEDROCK_PAYER:-$(state_get BEDROCK_PAYER)}"
        fi
    fi
    if [ -z "$BEDROCK_CUR" ]; then
        [ -t 0 ] || usage_error "--aws-bedrock-cur s3://<bucket>/<prefix>/<export name> is required with aws-bedrock: the S3 location of your Bedrock-only data export (create it first with the AWS CLI; see AI-BILLING-EXPORTER.md, Amazon Bedrock)"
        read -r -p "S3 location of your Bedrock-only data export (s3://<bucket>/<prefix>/<export name>): " BEDROCK_CUR
    fi
    [[ "$BEDROCK_CUR" =~ ^s3://([a-z0-9][a-z0-9.-]{1,61}[a-z0-9])/([A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*)/*$ ]] \
        || usage_error "--aws-bedrock-cur must be s3://<bucket>/<prefix>/<export name> (got '$BEDROCK_CUR'): the export's S3 bucket, its path prefix and its name"
    BR_BUCKET="${BASH_REMATCH[1]}"; BR_PREFIX="${BASH_REMATCH[2]}"
    BEDROCK_CUR="s3://$BR_BUCKET/$BR_PREFIX"
    [ -z "$BEDROCK_PAYER" ] || check_value --aws-bedrock-billing-account "$BEDROCK_PAYER" '^[0-9]{12}$' "a 12-digit AWS account id (the payer)"
}

check_bedrock_export() {  # the export is the customer's: only look whether AWS has delivered it yet
    [ -n "$(first_file "$BR_BUCKET" "$BR_PREFIX/metadata/")" ] \
        || log_warn "no files of the export at $BEDROCK_CUR/metadata/ yet, or you may not list that bucket. AWS delivers a new export within 24 hours; check the location if it has been longer. The exporter reads it at every run"
}

cmd_install() {
    local before=""; [ ! -f "$STATE_FILE" ] || before="$(state_get RELEASE)"
    [ -n "$RELEASE" ] || usage_error "--release <tag> is required"
    check_providers
    check_value --backfill-months "$BACKFILL" '^([0-9]|[1-9][0-9]|1[01][0-9]|120)$' "a whole number from 0 to 120"
    check_value --requester-mode "$REQUESTER_MODE" '^(full|hashed)$' "full or hashed"
    [ -z "$CLOUDPI_ACCOUNT" ] || check_value --cloudpi-account-id "$CLOUDPI_ACCOUNT" '^[0-9]{12}$' "a 12-digit AWS account id"
    [ -z "$CLOUDPI_ACCOUNT" ] || [ -n "$CLOUDPI_EXTERNAL_ID" ] || usage_error "--cloudpi-external-id is required with --cloudpi-account-id"
    if [ -f "$STATE_FILE" ]; then
        # the region as check_aws_identity will resolve it (--region / AWS_REGION, else the AWS CLI's), so running the
        # install again with the region from `aws configure` is not taken for another region (review, 2026-12-04)
        [ -n "$REGION" ] || REGION="$(aws configure get region 2>/dev/null || true)"
        local saved_region; saved_region="$(state_get REGION)"
        [ -z "$REGION" ] || [ "$saved_region" = "$REGION" ] \
            || die "the stack $STACK is already installed in region $saved_region: use --stack <another name> for a second install in $REGION"
    fi
    need_tool aws; need_tool curl
    if [ -z "$ALARM_EMAIL" ]; then
        log_warn "no --alarm-email: a failed run raises the CloudWatch alarm, but nobody is told. Add --alarm-email <address>, or watch the stack's CloudWatch alarm yourself"
    fi
    check_aws_identity
    choose_bucket
    ! provider_on aws-bedrock || check_bedrock_export
    # Ask for the keys now, so a missing key stops the install before anything is created.
    if provider_on anthropic; then ANTHROPIC_KEY="$(read_key anthropic)"; fi
    if provider_on openai; then OPENAI_KEY="$(read_key openai)"; fi
    WORKDIR="$(mktemp -d)"
    fetch_release "$RELEASE"
    grep -q "ExistingBucketName" "$TEMPLATE_PATH" || ! $NEW_STACK \
        || die "release $RELEASE is too old for this script: it can't write to a bucket of yours. Use ai-exporter-0.5.0 or newer"
    local has_bedrock=false; ! grep -q "EnableAwsBedrock" "$TEMPLATE_PATH" || has_bedrock=true
    ! provider_on aws-bedrock || $has_bedrock \
        || die "release $RELEASE is too old for Bedrock: use a release with Bedrock support (ai-exporter-0.6.0 or newer)"
    upload_zip
    local enable_anthropic=false enable_openai=false
    provider_on anthropic && enable_anthropic=true
    provider_on openai && enable_openai=true
    local params=("CodeBucket=$CODE_BUCKET" "CodeKey=$(code_key)" "EnableAnthropic=$enable_anthropic"
                  "EnableOpenAI=$enable_openai" "BackfillMonths=$BACKFILL" "RequesterMode=$REQUESTER_MODE"
                  "ScheduleExpression=$SCHEDULE" "OutputPrefix=$OUTPUT_PREFIX")
    if provider_on aws-bedrock; then
        local source=export; ! $BEDROCK_FULL || source=full_cur
        params+=("EnableAwsBedrock=true" "AwsBedrockBillBucket=$BR_BUCKET" "AwsBedrockBillPrefix=$BR_PREFIX"
                 "AwsBedrockBillSource=$source" "AwsBedrockBillingAccount=$BEDROCK_PAYER")
    elif $has_bedrock; then
        params+=("EnableAwsBedrock=false")
    fi
    ! $NEW_STACK || params+=("ExistingBucketName=$OUTPUT_BUCKET_NAME")   # an installed stack keeps the bucket it has
    [ -z "$BUCKET_KMS" ] || params+=("OutputKmsKeyArn=$BUCKET_KMS")
    [ -z "$ALARM_EMAIL" ] || params+=("AlarmEmail=$ALARM_EMAIL")
    [ -z "$CLOUDPI_ACCOUNT" ] || params+=("CloudPiAccountId=$CLOUDPI_ACCOUNT" "CloudPiExternalId=$CLOUDPI_EXTERNAL_ID")
    deploy_stack "${params[@]}"
    [ -z "$ANTHROPIC_KEY" ] || store_key anthropic "$ANTHROPIC_KEY"
    [ -z "$OPENAI_KEY" ] || store_key openai "$OPENAI_KEY"
    ANTHROPIC_KEY="" OPENAI_KEY=""
    save_state
    show_plan
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "installed. Files go to s3://$OUTPUT_BUCKET_NAME/$OUTPUT_PREFIX/ every day at the scheduled time."
    local role; role="$(stack_output CloudPiReadRoleArn)"
    log_info "for CloudPi's onboarding screen: bucket $OUTPUT_BUCKET_NAME, folder $OUTPUT_PREFIX${role:+, role $role}"
    warn_new_folder "$before"
    log_info "start a run now with: ./setup-ai-exporter.sh run-now --stack $STACK"
}

cmd_upgrade() {
    [ -n "$POSITIONAL" ] || usage_error "upgrade needs the release tag: ./setup-ai-exporter.sh upgrade <tag>"
    load_state
    local before="$RELEASE"
    need_tool aws; need_tool curl
    WORKDIR="$(mktemp -d)"
    check_aws_identity
    fetch_release "$POSITIONAL"
    ! provider_on aws-bedrock || grep -q "EnableAwsBedrock" "$TEMPLATE_PATH" \
        || die "release $POSITIONAL is too old for Bedrock, which this install reads: use a release with Bedrock support (ai-exporter-0.6.0 or newer)"
    check_bucket "$CODE_BUCKET"
    upload_zip
    # Only the code changes; CloudFormation keeps every other setting as it is.
    deploy_stack "CodeBucket=$CODE_BUCKET" "CodeKey=$(code_key)"
    save_state
    show_plan
    OUTPUT_PREFIX="$(stack_param OutputPrefix)"; OUTPUT_PREFIX="${OUTPUT_PREFIX:-ai-billing}"
    warn_new_folder "$before"
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "upgraded to $RELEASE"
}

cmd_set_key() {
    local provider="$POSITIONAL"
    [[ "$provider" =~ ^(anthropic|openai)$ ]] || usage_error "set-key needs the provider: anthropic or openai"
    load_state
    need_tool aws
    provider_on "$provider" || die "$provider is not turned on in this install"
    # Read into a variable first: a failed read must stop here, not pass an empty key on to store_key.
    local key
    key="$(read_key "$provider")"
    WORKDIR="$(mktemp -d)"
    store_key "$provider" "$key"
}

cmd_run_now() {
    load_state
    need_tool aws
    WORKDIR="$(mktemp -d)"
    local fn; fn="$(stack_output FunctionName)"
    [ -n "$fn" ] || die "the stack $STACK was not found in $REGION"
    mutate aws lambda invoke --invocation-type Event --function-name "$fn" --payload '{"mode": "plan"}' \
        --cli-binary-format raw-in-base64-out --region "$REGION" "$WORKDIR/run.json" > /dev/null
    if $DRY_RUN; then log_done "" "start a run of $fn now"; log_dry_run_end; return 0; fi
    log_info "run started; see ./setup-ai-exporter.sh status --stack $STACK in a few minutes"
}

cmd_status() {
    load_state
    need_tool aws
    local status bucket prefix latest
    status="$(query aws cloudformation describe-stacks --stack-name "$STACK" --region "$REGION" --query "Stacks[0].StackStatus" --output text 2>/dev/null || true)"
    echo "stack:    $STACK (${status:-not found}) in $REGION"
    echo "release:  $RELEASE"
    bucket="$(stack_output OutputBucketName)"; prefix="$(stack_output OutputPrefix)"
    [ -n "$bucket" ] || return 0
    echo "files:    s3://$bucket/$prefix/"
    latest="$(query aws s3api list-objects-v2 --bucket "$bucket" --prefix "$prefix/_runs/" --region "$REGION" \
        --query "sort_by(Contents, &LastModified)[-1].Key" --output text 2>/dev/null || true)"
    if [ -z "$latest" ] || [ "$latest" = "None" ]; then echo "last run: none yet"; return 0; fi
    # A run writes one log per provider-month: show them all, so a failure is never hidden behind a newer success.
    local run_dir="${latest%/*}/" keys key
    echo "last run: ${run_dir%/}"
    keys="$(query aws s3api list-objects-v2 --bucket "$bucket" --prefix "$run_dir" --region "$REGION" \
        --query "Contents[].Key" --output text 2>/dev/null || true)"
    for key in $keys; do
        echo "--- ${key##*/}"
        query aws s3 cp "s3://$bucket/$key" - --region "$REGION" 2>/dev/null || true
    done
}

cmd_uninstall() {
    load_state
    need_tool aws
    local bucket answer what versioning
    bucket="$(stack_output OutputBucketName)"
    what="the stack $STACK in $REGION"
    # Only a bucket this stack itself created (older releases) may ever be deleted, and only on CloudFormation's word.
    if $DELETE_DATA && [ -n "$bucket" ]; then
        local owned
        owned="$(query aws cloudformation describe-stack-resource --stack-name "$STACK" --region "$REGION" \
            --logical-resource-id OutputBucket --query StackResourceDetail.PhysicalResourceId --output text 2>/dev/null || true)"
        [ "$owned" = "$bucket" ] || die "the bucket $bucket is your own, so this script will not delete it: nothing was deleted. Uninstall without --delete-data, then delete the folders $(stack_output OutputPrefix)/ and ai-exporter/ in it yourself if you no longer need them"
    fi
    if $DELETE_DATA && [ -n "$bucket" ]; then
        what="$what AND all FOCUS billing files in s3://$bucket (this cannot be undone)"
        # Checked before anything is deleted: s3 rm leaves old versions behind, so delete-bucket would fail later.
        versioning="$(query aws s3api get-bucket-versioning --bucket "$bucket" --region "$REGION" --query Status --output text)"             || die "could not check whether the bucket $bucket has versioning turned on: nothing was deleted"
        if [ "$versioning" = "Enabled" ] || [ "$versioning" = "Suspended" ]; then
            die "the bucket $bucket has versioning turned on, so --delete-data cannot remove every file version: nothing was deleted. Empty the bucket (all versions) in the S3 console first, or uninstall without --delete-data"
        fi
    fi
    if ! $ASSUME_YES; then
        [ -t 0 ] || die "uninstall deletes $what: confirm by running it in a terminal, or add --yes"
        read -r -p "Delete $what? Type yes: " answer
        [ "$answer" = "yes" ] || die "not deleted"
    fi
    log_step "deleting stack $STACK"
    mutate aws cloudformation delete-stack --stack-name "$STACK" --region "$REGION"
    mutate aws cloudformation wait stack-delete-complete --stack-name "$STACK" --region "$REGION"
    if $DELETE_DATA && [ -n "$bucket" ]; then
        log_step "deleting the bucket $bucket and every file in it"
        mutate aws s3 rm "s3://$bucket" --recursive --region "$REGION"
        mutate aws s3api delete-bucket --bucket "$bucket" --region "$REGION"
    elif [ -n "$bucket" ]; then
        log_info "the bucket $bucket and its FOCUS files are kept"
    fi
    log_info "the Lambda zips in s3://$CODE_BUCKET/ai-exporter/ are kept; delete them yourself if you no longer need them"
    $DRY_RUN || rm -f "$STATE_FILE"
}

main() {
    local cmd="${1:-}"
    [ $# -eq 0 ] || shift
    case "$cmd" in
        -h|--help|help) usage; exit 0 ;;
        install|upgrade|set-key|run-now|status|uninstall) ;;
        add-gateway-source|set-gateway-source|remove-gateway-source|add-account-map|list-gateway-sources) ;;
        "") usage; exit 2 ;;
        *) usage_error "unknown command '$cmd'" ;;
    esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --release) need_value "$@"; RELEASE="$2"; shift 2 ;;
            --providers) need_value "$@"; PROVIDERS="$2"; shift 2 ;;
            --region) need_value "$@"; REGION="$2"; REGION_FLAG="$2"; shift 2 ;;
            --stack) need_value "$@"; STACK="$2"; shift 2 ;;
            --backfill-months) need_value "$@"; BACKFILL="$2"; shift 2 ;;
            --requester-mode) need_value "$@"; REQUESTER_MODE="$2"; shift 2 ;;
            --schedule) need_value "$@"; SCHEDULE="$2"; shift 2 ;;
            --alarm-email) need_value "$@"; ALARM_EMAIL="$2"; shift 2 ;;
            --output-bucket) need_value "$@"; OUTPUT_BUCKET_NAME="$2"; shift 2 ;;
            --output-prefix) need_value "$@"; OUTPUT_PREFIX="$2"; PREFIX_GIVEN=1; shift 2 ;;
            --code-bucket) need_value "$@"; CODE_BUCKET="$2"; shift 2 ;;
            --cloudpi-account-id) need_value "$@"; CLOUDPI_ACCOUNT="$2"; shift 2 ;;
            --cloudpi-external-id) need_value "$@"; CLOUDPI_EXTERNAL_ID="$2"; shift 2 ;;
            --expect-sha256) need_value "$@"; EXPECT_SHA="$2"; shift 2 ;;
            --expect-template-sha256) need_value "$@"; EXPECT_TEMPLATE_SHA="$2"; shift 2 ;;
            --logs) need_value "$@"; GW_LOGS="$2"; shift 2 ;;
            --bucket-kms-key-arn) need_value "$@"; BUCKET_KMS="$2"; shift 2 ;;
            --name) need_value "$@"; GW_NAME="$2"; shift 2 ;;
            --type) need_value "$@"; GW_TYPE="$2"; shift 2 ;;
            --bucket) need_value "$@"; GW_BUCKET="$2"; shift 2 ;;
            --prefix) [ $# -ge 2 ] || usage_error "--prefix needs a value"; GW_PREFIX="$2"; shift 2 ;;
            --kms-key-arn) need_value "$@"; GW_KMS="$2"; shift 2 ;;
            --no-person-ids) need_value "$@"; GW_NO_PERSON="$2"; shift 2 ;;
            --anthropic-workspaces) need_value "$@"; ANT_WS="$2"; shift 2 ;;
            --anthropic-keys) need_value "$@"; ANT_KEYS="$2"; shift 2 ;;
            --anthropic-all) ANT_ALL=true; shift ;;
            --openai-projects) need_value "$@"; OAI_PROJ="$2"; shift 2 ;;
            --openai-keys) need_value "$@"; OAI_KEYS="$2"; shift 2 ;;
            --openai-all) OAI_ALL=true; shift ;;
            --source) need_value "$@"; MAP_SOURCE="$2"; shift 2 ;;
            --provider) need_value "$@"; MAP_PROVIDER="$2"; shift 2 ;;
            --account) need_value "$@"; MAP_ACCOUNT="$2"; shift 2 ;;
            --model-id) need_value "$@"; MAP_MODEL="$2"; shift 2 ;;
            --api-base) need_value "$@"; MAP_API="$2"; shift 2 ;;
            --key-alias) need_value "$@"; MAP_KEY_ALIAS="$2"; shift 2 ;;
            --connection) need_value "$@"; GW_CONNECTIONS+="${GW_CONNECTIONS:+,}$2"; shift 2 ;;
            --agent-key) need_value "$@"; GW_AGENT_KEY="$2"; shift 2 ;;
            --slice-keys) need_value "$@"; GW_SLICE_KEYS="$2"; shift 2 ;;
            --aws-bedrock-cur) need_value "$@"; BEDROCK_CUR="$2"; shift 2 ;;
            --aws-bedrock-full-cur) BEDROCK_FULL=true; shift ;;
            --aws-bedrock-billing-account) need_value "$@"; BEDROCK_PAYER="$2"; shift 2 ;;
            --aws-bedrock-logs) need_value "$@"; GW_BEDROCK_LOGS="$2"; shift 2 ;;
            --regions) need_value "$@"; GW_REGIONS="$2"; shift 2 ;;
            --aws-bedrock-accounts) need_value "$@"; BR_ACCOUNTS="$2"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --yes) ASSUME_YES=true; shift ;;
            --delete-data) DELETE_DATA=true; shift ;;
            -h|--help) usage; exit 0 ;;
            -*) usage_error "unknown option '$1'" ;;
            *) [ -z "$POSITIONAL" ] || usage_error "unexpected argument '$1'"; POSITIONAL="$1"; shift ;;
        esac
    done
    check_value --stack "$STACK" '^[A-Za-z][A-Za-z0-9-]{0,127}$' "a CloudFormation stack name (letters, digits, '-')"
    [ -z "$EXPECT_SHA" ] || check_value --expect-sha256 "$EXPECT_SHA" '^[0-9a-f]{64}$' "a SHA-256 (64 lowercase hex characters)"
    [ -z "$EXPECT_TEMPLATE_SHA" ] || check_value --expect-template-sha256 "$EXPECT_TEMPLATE_SHA" '^[0-9a-f]{64}$' "a SHA-256 (64 lowercase hex characters)"
    STATE_FILE="${AI_EXPORTER_STATE:-${AI_EXPORTER_STATE_DIR:-$SCRIPT_DIR}/.cloudpi-ai-exporter.$STACK.state}"
    case "$cmd" in
        install) cmd_install ;;
        upgrade) cmd_upgrade ;;
        set-key) cmd_set_key ;;
        run-now) cmd_run_now ;;
        status) cmd_status ;;
        uninstall) cmd_uninstall ;;
        add-gateway-source) cmd_gateway_source add ;;
        set-gateway-source) cmd_gateway_source set ;;
        remove-gateway-source) cmd_remove_gateway_source ;;
        add-account-map) cmd_add_account_map ;;
        list-gateway-sources) cmd_list_gateway_sources ;;
    esac
}

main "$@"
