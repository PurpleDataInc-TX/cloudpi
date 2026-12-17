#!/bin/bash
# =============================================================================
# CloudPi - AI billing exporter setup, GCP edition
# =============================================================================
# Installs the AI billing exporter in YOUR Google Cloud project: one Cloud Run job that collects Anthropic (Claude)
# and OpenAI cost and usage every day, converts it to FOCUS 1.5 and writes it to a GCS bucket you already have. The
# same exporter and the same commands as setup-ai-exporter.sh on AWS. See AI-BILLING-EXPORTER.md.
#
#   ./setup-ai-exporter-gcp.sh install --release ai-exporter-0.5.0 --bucket acme-billing --region us-central1
#   ./setup-ai-exporter-gcp.sh upgrade ai-exporter-0.4.1
#   ./setup-ai-exporter-gcp.sh set-key openai        # store a new admin key (key rotation)
#   ./setup-ai-exporter-gcp.sh run-now               # start today's run now
#   ./setup-ai-exporter-gcp.sh status
#   ./setup-ai-exporter-gcp.sh uninstall [--delete-data]
#   ./setup-ai-exporter-gcp.sh add-gateway-source --logs gs://acme-llm-logs/gateway-logs
#
# The release's GCP package (ai-exporter-gcp-<version>.tar.gz: a Dockerfile, the exporter and its pinned versions) is
# downloaded into ./ai-exporter/<tag>, checked against the SHA-256 in the release manifest (pin it with
# --expect-sha256 obtained from CloudPi through another channel), and built by Cloud Build in your project
# as the stack's own build service account (`gcloud builds submit`, into Artifact Registry repository
# cloud-run-source-deploy), then deployed as the Cloud Run job: no image of ours is pulled from a registry.
# Admin keys go to Secret Manager only through private temporary files: never on a command line, never in a log,
# never in the state file. They are read from a hidden prompt (or ANTHROPIC_ADMIN_KEY / OPENAI_ADMIN_KEY).
# Each stack has its own state files (.cloudpi-ai-exporter-gcp.<stack>.state, .params.state and .gateway.state: ids and
# settings).
# Needs: the gcloud CLI, signed in (gcloud auth login) as an Owner of the project, curl, sha256sum (or shasum).
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_ROOT="${AI_EXPORTER_DIR:-$SCRIPT_DIR/ai-exporter}"
STATE_FILE="" PARAMS_STATE=""   # one pair per stack, set in main once --stack is known
RELEASE_BASE="${AI_EXPORTER_RELEASE_BASE:-https://github.com/PurpleDataInc-TX/cloudpi/releases/download}"
BUILD_RETRY_WAIT="${AI_EXPORTER_BUILD_RETRY_WAIT:-30}"   # seconds between builds refused while a new role applies
MONITORING_API="${AI_EXPORTER_MONITORING_API:-https://monitoring.googleapis.com/v3}"
IAM_RETRIES="${AI_EXPORTER_IAM_RETRIES:-12}" IAM_RETRY_SECONDS="${AI_EXPORTER_IAM_RETRY_SECONDS:-10}"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

DRY_RUN=false ASSUME_YES=false DELETE_DATA=false
STACK="cloudpi-ai-exporter" PROJECT="" REGION="" RELEASE="" OLD_ORG_ID="" PROVIDERS="anthropic,openai" BACKFILL=2
REQUESTER_MODE="full" SCHEDULE="0 6 * * *" ALARM_EMAIL="" OUTPUT_BUCKET="" OUTPUT_PREFIX="ai-billing" PREFIX_GIVEN="" CLOUDPI_SA=""
BUCKET_KIND=""   # "existing": the bucket is yours (the script never changes or deletes it); empty: an older release made it
POSITIONAL="" EXPECT_SHA="" SOURCE_PATH="" SOURCE_SHA="" WORKDIR="" ACCOUNT=""
ANTHROPIC_KEY="" OPENAI_KEY=""
SECRET_anthropic="" SECRET_openai=""   # the stack's Secret Manager secrets (resolve_secret_ids)
trap '[ -z "$WORKDIR" ] || rm -rf "$WORKDIR"' EXIT

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }
log_step() { echo -e "${BLUE}[STEP]${NC} $1"; }
log_done() {  # log_done <what was done> <what a dry run would do>: a dry run never claims a change
    if $DRY_RUN; then [ -z "$2" ] || echo "  (dry run) would $2"; else [ -z "$1" ] || log_info "$1"; fi
}
log_dry_run_end() { log_info "dry run finished: nothing was changed. Run the same command without --dry-run to apply it."; }
ON_FAIL=""   # a function to undo a half-done change before exiting (review 2026-12-04)
die() { log_error "$1"; if [ -n "$ON_FAIL" ]; then local undo="$ON_FAIL"; ON_FAIL=""; "$undo"; fi; exit 1; }
usage_error() { log_error "$1"; echo "Run ./setup-ai-exporter-gcp.sh --help for the options." >&2; exit 2; }

# Every gcloud call names the project (never the CLI's changing default). Reads change nothing and always run;
# anything that changes GCP goes through `mutate`, which a dry run only prints.
gc() { gcloud "$@" --project "$PROJECT" --quiet; }
query() { gc "$@"; }
mutate() {
    if $DRY_RUN; then echo "  (dry run) gcloud $* --project $PROJECT"; return 0; fi
    gc "$@"
}

# A role granted to a service account created moments earlier can fail while IAM does not see it yet ("Service account
# ... does not exist"): retried for a while. Any other error stops at once.
mutate_iam() {
    if $DRY_RUN; then mutate "$@"; return 0; fi
    local try=1 err
    err="$(private_file ai-exporter-iam-error)"
    until gc "$@" > /dev/null 2> "$err"; do
        if [ "$try" -ge "$IAM_RETRIES" ] || ! grep -qiE "does not exist|not found|INVALID_ARGUMENT" "$err"; then
            sed 's/^/  /' "$err" >&2; rm -f "$err"
            return 1
        fi
        log_info "waiting for the new service account to reach IAM ($try/$IAM_RETRIES)..."
        sleep "$IAM_RETRY_SECONDS"; try=$((try + 1))
    done
    rm -f "$err"
}

usage() {
    cat <<'EOF'
Usage: ./setup-ai-exporter-gcp.sh <command> [options]

Commands
  install            deploy the exporter (Cloud Run job, daily schedule, secrets, alert); writes to your own bucket
  upgrade <tag>      move the job to another release; settings and keys stay as they are
  set-key <provider> store a new admin key for anthropic or openai (key rotation)
  run-now            start a run now instead of waiting for the daily schedule
  status             the job's last executions and the newest run logs
  uninstall          delete everything; the bucket and its FOCUS files are kept

Gateway sources (split each bill line per team / user by LLM-gateway logs; see AI-BILLING-EXPORTER.md)
  add-gateway-source     read a gateway's logs: --logs gs://<bucket>[/<folder>] (LiteLLM's GCS_BUCKET_NAME)
                         It is a LiteLLM source that splits every OpenAI and Anthropic bill line. Only if you need it:
                           --name <name>   for a second gateway (default: the type)
                           --type litellm|langfuse|cloudpi_record
                           a narrower scope, one per provider (needed with two gateways):
                             --openai-projects <ids> | --openai-keys <ids> | --openai-all
                             --anthropic-workspaces <ids> | --anthropic-keys <ids> | --anthropic-all
                         optional: --no-person-ids <ids>
                         The job's service account gets Storage Object Viewer on that bucket: you need permission to
                         change the bucket's IAM policy.
                         --type langfuse (a Langfuse AI Gateway's Blob Storage export, JSONL): the folder is the
                         export's prefix and project id (<prefix>/<project id>), and every LLM connection that bills
                         directly to OpenAI or Anthropic:
                           --connection <connection name>=openai|anthropic   (repeat it for each connection)
                         optional: --agent-key <key metadata field naming the agent> (default agent),
                         --slice-keys <key metadata fields to keep, comma-separated> (default all)
  set-gateway-source     the same options: replace a source's settings (its scope stays unless you give one)
  remove-gateway-source  [--name <name>]: stop reading it and remove its read access
  add-account-map        --source <name> --provider anthropic|openai --account <workspace or project id>
                         and --model-id / --api-base / --key-alias (LiteLLM) or --connection <name> (Langfuse):
                         which gateway calls belong to which account
  list-gateway-sources   the sources and account map of this install
  These change only the job's settings (gcloud run jobs update: no new build), and keep the other settings.

Install options
  --release <tag>              REQUIRED. GitHub Release of cloudpi to install, for example ai-exporter-0.4.0
  --bucket <name>              your existing GCS bucket for the FOCUS files (asked for if left out). The script never
                               creates a bucket, changes its settings or deletes it; it only gives the job access to
                               the exporter's folder in it
  --region <region>            REQUIRED. Cloud Run region, for example us-central1; it must also offer Cloud Scheduler
  --project <id>               project to install into (default: gcloud's current project)
  --providers <list>           anthropic,openai (default), anthropic or openai
  --stack <name>               name of this install (default cloudpi-ai-exporter; lowercase, at most 24 characters)
  --backfill-months <n>        whole months before this one to collect once (default 2: 3 months with this one)
  --requester-mode <mode>      full (user ids, names, e-mails; default; CloudPi needs it) or hashed
  --schedule <expression>      daily schedule, cron, UTC (default "0 6 * * *")
  --alarm-email <address>      e-mail told when a run fails
  --output-prefix <prefix>     folder in that bucket (default ai-billing)
  --cloudpi-service-account <email>
                               the service account CloudPi reads the files with: read-only access to that folder
  --expect-sha256 <sha256>     install/upgrade only a GCP package with this SHA-256 (from CloudPi)

General options
  --dry-run                    print what would change, change nothing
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
json_name() { sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1; }   # stdin: a JSON answer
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
yaml_quote() { local s="${1//\'/\'\'}"; printf "'%s'" "$s"; }   # a YAML single-quoted scalar
private_file() {  # private_file <name>: a new file only this user can read, inside $WORKDIR (removed on any exit)
    [ -n "$WORKDIR" ] || die "internal error: no work folder for a private file"
    (umask 077; mktemp "$WORKDIR/$1.XXXXXX")
}
gc_path() {  # a path gcloud can open: on Windows (Git Bash) gcloud is a Windows program
    if command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi
}
provider_on() { [[ ",$PROVIDERS," == *",$1,"* ]]; }
secret_id() { local v="SECRET_$1"; echo "${!v}"; }
resolve_secret_ids() {  # each stack has its own secrets (review 2026-12-04: one shared name let a second stack
    # overwrite the first one's keys and an uninstall delete them). The name saved at install is kept; an install
    # made before per-stack names keeps the shared name it uses; a new install names them after the stack.
    local p saved
    for p in anthropic openai; do
        saved="$(state_get "SECRET_$p")"
        if [ -n "$saved" ]; then printf -v "SECRET_$p" '%s' "$saved"
        elif [ -f "$STATE_FILE" ]; then printf -v "SECRET_$p" '%s' "$p-admin-key"
        else printf -v "SECRET_$p" '%s' "${STACK}-$p-admin-key"; fi
    done
}
secret_owner() { query secrets describe "$1" --format='value(labels.managed-by)' 2>/dev/null; }   # exit 1: no secret
require_own_secret() {  # require_own_secret <id>: refuse a secret this install did not create
    local owner
    if owner="$(secret_owner "$1")" && [ "$owner" != "$STACK" ]; then
        die "a secret named $1 already exists in project $PROJECT and is not this install's (label managed-by: ${owner:-none}); use another --stack name, or remove that secret"
    fi
}

# Names, all from the stack (a GCP service account id is at most 30 characters)
job_name() { echo "$STACK"; }
job_sa() { echo "${STACK}-job@${PROJECT}.iam.gserviceaccount.com"; }
scheduler_sa() { echo "${STACK}-sched@${PROJECT}.iam.gserviceaccount.com"; }
build_sa() { echo "${STACK}-build@${PROJECT}.iam.gserviceaccount.com"; }
AR_REPO="cloud-run-source-deploy"   # the repository `gcloud run deploy --source` uses too
scheduler_job() { echo "${STACK}-daily"; }

# -- release ---------------------------------------------------------------------------------------------------------
fetch_release() {
    local tag="$1" base dir manifest file got want
    [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "release '$tag' is not a valid tag (for example ai-exporter-0.4.0)"
    base="$RELEASE_BASE/$tag"; dir="$WORK_ROOT/$tag"
    mkdir -p "$dir"
    log_info "downloading release $tag from $base"
    download "$base/ai-exporter-manifest.json" "$dir/ai-exporter-manifest.json"
    manifest="$dir/ai-exporter-manifest.json"
    [ "$(json_field "$manifest" tag)" = "$tag" ] || die "the manifest of release $tag names release '$(json_field "$manifest" tag)': the release files do not belong together"
    file="$(json_field "$manifest" gcp_source_file)"
    [ -n "$file" ] || die "release $tag has no GCP edition (its manifest has no gcp_source_file): use a newer release"
    [[ "$file" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.tar\.gz$ ]] || die "the manifest of release $tag has no valid gcp_source_file"
    want="$(json_field "$manifest" gcp_source_sha256)"
    if [ -f "$dir/$file" ] && [ "$(sha256_of "$dir/$file")" = "$want" ]; then
        log_info "$file is already here and matches the release"
    else
        download "$base/$file" "$dir/$file"
    fi
    got="$(sha256_of "$dir/$file")"
    [ -n "$want" ] && [ "$got" = "$want" ] || die "the GCP package is damaged: its SHA-256 is ${got:0:12}..., the release says ${want:0:12}... (download the release again)"
    if [ -n "$EXPECT_SHA" ] && [ "$got" != "$EXPECT_SHA" ]; then
        die "the release package (SHA-256 ${got:0:12}...) does not match --expect-sha256 ${EXPECT_SHA:0:12}...: nothing was installed"
    fi
    SOURCE_PATH="$dir/$file"; SOURCE_SHA="$got"; RELEASE="$tag"
    log_info "release $tag verified (package SHA-256 ${SOURCE_SHA:0:12}...)"
}

unpack_source() {  # the package into a fresh folder of $WORKDIR; prints it
    local dir="$WORKDIR/source"
    rm -rf "$dir"; mkdir -p "$dir"
    tar -xzf "$SOURCE_PATH" -C "$dir"
    [ -f "$dir/Dockerfile" ] || die "the GCP package has no Dockerfile"
    echo "$dir"
}

# -- GCP -------------------------------------------------------------------------------------------------------------
check_gcloud() {
    need_tool gcloud
    ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -n 1)"
    if [ -z "$ACCOUNT" ]; then
        # signed in without a stored credential (an access token file, workload identity federation): the configured
        # account counts when gcloud can get a token for it (the token itself is never shown)
        ACCOUNT="$(gcloud config get-value account 2>/dev/null || true)"
        [ "$ACCOUNT" != "(unset)" ] || ACCOUNT=""
        if [ -n "$ACCOUNT" ] && ! gcloud auth print-access-token > /dev/null 2>&1; then ACCOUNT=""; fi
    fi
    [ -n "$ACCOUNT" ] || die "gcloud is not signed in (run: gcloud auth login)"
    [ -n "$PROJECT" ] || PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
    if [ -z "$PROJECT" ] || [ "$PROJECT" = "(unset)" ]; then
        usage_error "no project: pass --project <id> or run gcloud config set project <id>"
    fi
    check_value --project "$PROJECT" '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "a project id"
    query projects describe "$PROJECT" --format='value(projectId)' > /dev/null 2>&1 \
        || die "project $PROJECT is not available to $ACCOUNT"
    log_info "working as $ACCOUNT, project $PROJECT"
}

ensure_service_account() {  # ensure_service_account <id> <display name>
    local email="$1@$PROJECT.iam.gserviceaccount.com"
    if query iam service-accounts describe "$email" --format='value(email)' > /dev/null 2>&1; then return 0; fi
    mutate iam service-accounts create "$1" --display-name "$2" > /dev/null
    log_done "service account $email created" "create the service account $email"
}

write_env_file() {  # write_env_file <file>: the job's environment (no secrets: the keys stay in Secret Manager)
    local file="$1" ant=false oai=false ant_secret="" oai_secret="" config
    if provider_on anthropic; then ant=true; ant_secret="$(secret_id anthropic)"; fi
    if provider_on openai; then oai=true; oai_secret="$(secret_id openai)"; fi
    # releases before 0.5.0 stop without their org id; newer ones have none, and ignore it
    config="{"; [ -z "$OLD_ORG_ID" ] || config="{\"org_id\": \"$(json_escape "$OLD_ORG_ID")\", "
    config="$config\"output\": {\"bucket\": \"$OUTPUT_BUCKET\", \"prefix\": \"$(json_escape "$OUTPUT_PREFIX")\"},"
    config="$config \"requester_mode\": \"$REQUESTER_MODE\", \"backfill_months\": $BACKFILL, \"sources\": {"
    config="$config \"anthropic\": {\"enabled\": $ant, \"secret_name\": \"$ant_secret\"},"
    config="$config \"openai\": {\"enabled\": $oai, \"secret_name\": \"$oai_secret\"}}$(gw_config)}"
    {
        printf 'AI_EXPORTER_CONFIG: %s\n' "$(yaml_quote "$config")"
        printf 'OUTPUT_BUCKET: %s\n' "$(yaml_quote "$OUTPUT_BUCKET")"
        printf 'OUTPUT_PREFIX: %s\n' "$(yaml_quote "$OUTPUT_PREFIX")"
        printf 'GCP_PROJECT: %s\n' "$(yaml_quote "$PROJECT")"
    } > "$file"
}

ensure_build_access() {  # the image is built as the stack's own service account, never a project default one
    # (hardened projects delete or disable those; then `run jobs deploy --source` cannot build at all)
    ensure_service_account "${STACK}-build" "AI billing exporter: builds the job's image"
    mutate_iam projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$(build_sa)" \
        --role roles/cloudbuild.builds.builder --condition=None \
        || die "could not give $(build_sa) the Cloud Build builder role"
    if ! query artifacts repositories describe "$AR_REPO" --location "$REGION" --format='value(name)' > /dev/null 2>&1; then
        mutate artifacts repositories create "$AR_REPO" --repository-format docker --location "$REGION" \
            --description "Cloud Run images" > /dev/null || die "could not create the Artifact Registry repository $AR_REPO in $REGION"
        log_done "Artifact Registry repository $AR_REPO created in $REGION" "create the Artifact Registry repository $AR_REPO in $REGION"
    fi
}

deploy_job() {  # deploy_job <env file>: build the package with Cloud Build and create or update the Cloud Run job
    local env="$1" src image
    src="$(unpack_source)"
    image="$REGION-docker.pkg.dev/$PROJECT/$AR_REPO/$(job_name):${SOURCE_SHA:0:12}"
    ensure_build_access
    log_step "building the job's image with Cloud Build as $(build_sa) (a few minutes)"
    # --billing-project: Cloud Build is otherwise charged to the signed-in account's own project, which for a service
    # account of another project need not have Cloud Build at all (live test 2026-12-02)
    # A build account created moments ago may not have its role yet: Google applies a new role within a few minutes
    # (live test 2026-12-04: three fresh installs refused "does not have storage.objects.get" on the build source).
    # Only that refusal is retried; any other failure stops at once.
    local attempt="" out
    if $DRY_RUN; then   # show the command (the loop below captures its output)
        mutate builds submit "$(gc_path "$src")" --tag "$image" --region "$REGION" --billing-project "$PROJECT"             --service-account "projects/$PROJECT/serviceAccounts/$(build_sa)" --default-buckets-behavior regional-user-owned-bucket
        attempt=done
    fi
    [ "$attempt" = done ] || for attempt in 1 2 3 4 5 6 7 8; do
        if out="$(mutate builds submit "$(gc_path "$src")" --tag "$image" --region "$REGION" --billing-project "$PROJECT" \
            --service-account "projects/$PROJECT/serviceAccounts/$(build_sa)" \
            --default-buckets-behavior regional-user-owned-bucket 2>&1 > /dev/null)"; then
            break
        fi
        # only the new build account's missing role is waited for; any other refusal is a real error, shown at once
        if [[ "$out" == *"does not have storage.objects.get access"* ]] && [ "$attempt" -lt 8 ]; then
            log_info "the build account's new role is not active yet (Google applies new roles within a few minutes); trying again in ${BUILD_RETRY_WAIT}s"
            sleep "$BUILD_RETRY_WAIT"
            continue
        fi
        printf '%s\n' "$out" >&2
        die "the image build failed: see Cloud Build's history in project $PROJECT (region $REGION). The build runs as $(build_sa) with roles/cloudbuild.builds.builder"
    done
    log_step "deploying the Cloud Run job $(job_name) in $REGION"
    mutate run jobs deploy "$(job_name)" --image "$image" --region "$REGION" \
        --service-account "$(job_sa)" --env-vars-file "$(gc_path "$env")" \
        --tasks 1 --max-retries 0 --task-timeout 4h --memory 2Gi --cpu 1 \
        || die "the job deploy failed: see the job $(job_name) in Cloud Run (region $REGION, project $PROJECT)"
}

store_key() {  # store_key <provider> <key>: a new secret version, through a private temporary file
    local provider="$1" key="$2" id tmp
    [ -n "$key" ] || die "refusing to store an empty $provider admin key"
    id="$(secret_id "$provider")"
    require_own_secret "$id"
    if $DRY_RUN; then log_done "" "store the $provider admin key as a new version of secret $id"; return 0; fi
    tmp="$(private_file ai-exporter-key)"
    printf '%s' "$key" > "$tmp"
    gc secrets versions add "$id" --data-file "$(gc_path "$tmp")" > /dev/null \
        || { rm -f "$tmp"; die "could not store the $provider admin key in secret $id"; }
    rm -f "$tmp"
    log_info "$provider admin key stored in Secret Manager ($id)"
}

ensure_secret() {  # ensure_secret <provider>: the secret, readable by the job's service account only
    local id; id="$(secret_id "$1")"
    require_own_secret "$id"
    if ! query secrets describe "$id" --format='value(name)' > /dev/null 2>&1; then
        mutate secrets create "$id" --replication-policy automatic --labels "managed-by=$STACK" > /dev/null
        log_done "secret $id created" "create the secret $id"
    fi
    mutate_iam secrets add-iam-policy-binding "$id" --member "serviceAccount:$(job_sa)" \
        --role roles/secretmanager.secretAccessor || die "could not let the job read the secret $id"
}

# The bucket is yours: the script never creates one, changes its settings or deletes it.
choose_bucket() {  # sets OUTPUT_BUCKET and BUCKET_KIND
    local given="${OUTPUT_BUCKET:-$GW_BUCKET}"
    if [ -f "$STATE_FILE" ]; then    # this stack is installed: its bucket and folders stay as they are
        local current; current="$(state_get OUTPUT_BUCKET)"
        [ -z "$given" ] || [ "$given" = "$current" ] || die "the stack $STACK already writes to the bucket $current: leave out --bucket, or use --stack <another name> for a second install"
        OUTPUT_BUCKET="$current"; BUCKET_KIND="$(state_get BUCKET_KIND)"
        OLD_ORG_ID="$(state_get ORG_ID)"
        [ -n "$PREFIX_GIVEN" ] || OUTPUT_PREFIX="$(state_get OUTPUT_PREFIX)"
    else
        if [ -z "$given" ]; then
            [ -t 0 ] || usage_error "--bucket <your GCS bucket for the billing files> is required"
            read -r -p "GCS bucket for the billing files (it must exist already): " given
        fi
        OUTPUT_BUCKET="$given"; BUCKET_KIND="existing"
    fi
    check_value --bucket "$OUTPUT_BUCKET" '^[a-z0-9][a-z0-9_.-]{1,61}[a-z0-9]$' "a GCS bucket name (without gs:// or a folder)"
    query storage buckets describe "gs://$OUTPUT_BUCKET" --format='value(name)' > /dev/null 2>&1 \
        || die "cannot use the bucket $OUTPUT_BUCKET: it must exist already, and $ACCOUNT must be allowed to see it. Nothing was deployed"
    [ "$BUCKET_KIND" = existing ] || return 0
    # access to one folder only needs uniform bucket-level access (the default for new buckets)
    [ "$(query storage buckets describe "gs://$OUTPUT_BUCKET" --format='value(uniform_bucket_level_access)' 2>/dev/null || true)" != "False" ] \
        || die "the bucket $OUTPUT_BUCKET does not use uniform bucket-level access, so the job cannot be limited to its own folder: turn it on, or use another bucket. Nothing was deployed"
    if [ ! -f "$STATE_FILE" ] && [ -n "$(first_file "$OUTPUT_BUCKET" "$OUTPUT_PREFIX/")" ]; then
        log_warn "gs://$OUTPUT_BUCKET/$OUTPUT_PREFIX/ already has files. That is fine when you reinstall; if another exporter writes there, stop and pass --output-prefix <another folder>"
    fi
}

first_file() {  # first_file <bucket> <prefix>: one name under it; empty when there is none or it cannot be listed
    query storage ls "gs://$1/$2" 2>/dev/null | head -n 1 || true
}

ensure_bucket() {  # who may use the bucket
    local job_role="roles/storage.objectAdmin" condition=(--condition=None)
    if [ "$BUCKET_KIND" = existing ]; then
        # Your own bucket: only inside the exporter's folder (and the names of the bucket's files, which GCS cannot
        # limit to a folder).
        local file; file="$(private_file ai-exporter-condition)"
        printf '{"title": "AI billing exporter folder", "expression": "resource.name == \\"projects/_/buckets/%s\\" || resource.name.startsWith(\\"projects/_/buckets/%s/objects/%s/\\")"}\n' \
            "$OUTPUT_BUCKET" "$OUTPUT_BUCKET" "$OUTPUT_PREFIX" > "$file"
        condition=(--condition-from-file "$(gc_path "$file")"); job_role="roles/storage.objectUser"
    else
        local rule; rule="$(private_file ai-exporter-lifecycle)"
        printf '{"rule": [{"action": {"type": "Delete"}, "condition": {"age": 90, "matchesPrefix": ["%s/_runs/"]}}]}\n' \
            "$(json_escape "$OUTPUT_PREFIX")" > "$rule"
        mutate storage buckets update "gs://$OUTPUT_BUCKET" --lifecycle-file "$(gc_path "$rule")" > /dev/null
    fi
    mutate_iam storage buckets add-iam-policy-binding "gs://$OUTPUT_BUCKET" --member "serviceAccount:$(job_sa)" \
        --role "$job_role" "${condition[@]}" \
        || die "could not let the job write to the bucket $OUTPUT_BUCKET: you need permission to change its IAM policy (Storage Admin on it)"
    log_done "the job may write to gs://$OUTPUT_BUCKET/$OUTPUT_PREFIX/" "let the job write to gs://$OUTPUT_BUCKET/$OUTPUT_PREFIX/"
    if [ -n "$CLOUDPI_SA" ]; then
        mutate_iam storage buckets add-iam-policy-binding "gs://$OUTPUT_BUCKET" --member "serviceAccount:$CLOUDPI_SA" \
            --role roles/storage.objectViewer "${condition[@]}" || die "could not let CloudPi ($CLOUDPI_SA) read the bucket"
        log_done "CloudPi ($CLOUDPI_SA) may read the FOCUS files" "let CloudPi ($CLOUDPI_SA) read the FOCUS files"
    fi
}

ensure_schedule() {
    local uri="https://run.googleapis.com/v2/projects/$PROJECT/locations/$REGION/jobs/$(job_name):run" verb=create
    mutate_iam run jobs add-iam-policy-binding "$(job_name)" --region "$REGION" \
        --member "serviceAccount:$(scheduler_sa)" --role roles/run.invoker || die "could not let the scheduler start the job"
    if query scheduler jobs describe "$(scheduler_job)" --location "$REGION" --format='value(name)' > /dev/null 2>&1; then
        verb=update
    fi
    mutate scheduler jobs "$verb" http "$(scheduler_job)" --location "$REGION" --schedule "$SCHEDULE" --time-zone UTC \
        --uri "$uri" --http-method POST --oauth-service-account-email "$(scheduler_sa)" > /dev/null \
        || die "could not create the daily schedule $(scheduler_job)"
    log_done "daily schedule $(scheduler_job): \"$SCHEDULE\" UTC" "schedule the job daily at \"$SCHEDULE\" UTC"
}

monitoring() {  # monitoring <method> <path> [json file]: the Cloud Monitoring REST API; the token via a private file
    local method="$1" path="$2" body="${3:-}" header token out
    header="$(private_file ai-exporter-auth)"
    token="$(gcloud auth print-access-token 2>/dev/null)" || { rm -f "$header"; return 1; }
    printf 'Authorization: Bearer %s\n' "$token" > "$header"
    # The project pays the quota of these calls (a user's token otherwise counts against gcloud's own project).
    local args=(-sS --fail-with-body -X "$method" -H "@$header" -H "X-Goog-User-Project: $PROJECT")
    [ -z "$body" ] || args+=(-H "Content-Type: application/json" --data-binary "@$body")
    if ! out="$(curl "${args[@]}" "$MONITORING_API/projects/$PROJECT/$path")"; then
        rm -f "$header"
        [ -z "$out" ] || log_error "Cloud Monitoring answered: $out"   # Google's error text: never the token
        return 1
    fi
    rm -f "$header"
    echo "$out"
}

ensure_alert() {  # an alert on failed executions of the job (+ an e-mail channel when given); its names in the state
    local body answer
    if $DRY_RUN; then log_done "" "create an alert on failed executions of $(job_name)${ALARM_EMAIL:+, mailing $ALARM_EMAIL}"; return 0; fi
    if [ -n "$POLICY" ]; then log_info "the failed-run alert exists"; return 0; fi
    if [ -n "$ALARM_EMAIL" ]; then
        body="$(private_file ai-exporter-channel)"
        printf '{"type": "email", "displayName": "%s failed runs", "labels": {"email_address": "%s"}}\n' \
            "$STACK" "$(json_escape "$ALARM_EMAIL")" > "$body"
        answer="$(monitoring POST notificationChannels "$body")" || die "could not create the e-mail notification channel"
        CHANNEL="$(json_name <<< "$answer")"
    else
        log_warn "no --alarm-email: a failed run raises the alert, but nobody is told. Add --alarm-email <address>, or watch the alert yourself"
    fi
    body="$(private_file ai-exporter-policy)"
    printf '{"displayName": "AI billing exporter: a run failed (%s)", "combiner": "OR", "conditions": [{"displayName": "failed execution", "conditionThreshold": {"filter": "resource.type = \\"cloud_run_job\\" AND resource.labels.job_name = \\"%s\\" AND metric.type = \\"run.googleapis.com/job/completed_execution_count\\" AND metric.labels.result = \\"failed\\"", "comparison": "COMPARISON_GT", "thresholdValue": 0, "duration": "0s", "aggregations": [{"alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_DELTA"}]}}], "notificationChannels": [%s]}\n' \
        "$STACK" "$(job_name)" "${CHANNEL:+\"$CHANNEL\"}" > "$body"
    answer="$(monitoring POST alertPolicies "$body")" || die "could not create the failed-run alert"
    POLICY="$(json_name <<< "$answer")"
    log_info "failed-run alert created${ALARM_EMAIL:+ (mails $ALARM_EMAIL)}"
}

# -- admin keys ------------------------------------------------------------------------------------------------------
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

# -- state -----------------------------------------------------------------------------------------------------------
POLICY="" CHANNEL=""
save_state() {  # ids and names only, never a key
    $DRY_RUN && return 0
    (umask 077; printf '%s\n' "STACK=$STACK" "PROJECT=$PROJECT" "REGION=$REGION" "RELEASE=$RELEASE" ${OLD_ORG_ID:+"ORG_ID=$OLD_ORG_ID"} \
        "PROVIDERS=$PROVIDERS" "OUTPUT_BUCKET=$OUTPUT_BUCKET" "OUTPUT_PREFIX=$OUTPUT_PREFIX" "SCHEDULE=$SCHEDULE" \
        "BACKFILL=$BACKFILL" "REQUESTER_MODE=$REQUESTER_MODE" "BUCKET_KIND=$BUCKET_KIND" \
        "ALERT_POLICY=$POLICY" "ALERT_CHANNEL=$CHANNEL" "SECRET_anthropic=$SECRET_anthropic" "SECRET_openai=$SECRET_openai" > "$STATE_FILE")
}
state_get() { if [ -f "$STATE_FILE" ]; then sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1; fi; }
load_state() {
    [ -f "$STATE_FILE" ] || die "no install found for stack $STACK ($STATE_FILE is missing): run ./setup-ai-exporter-gcp.sh install first, or pass --stack <name>"
    local saved; saved="$(state_get PROJECT)"
    if [ -n "$PROJECT" ] && [ "$PROJECT" != "$saved" ]; then die "the stack $STACK is installed in project $saved, not $PROJECT"; fi
    PROJECT="$saved"; REGION="$(state_get REGION)"; RELEASE="$(state_get RELEASE)"; OLD_ORG_ID="$(state_get ORG_ID)"
    PROVIDERS="$(state_get PROVIDERS)"; OUTPUT_BUCKET="$(state_get OUTPUT_BUCKET)"; OUTPUT_PREFIX="$(state_get OUTPUT_PREFIX)"
    SCHEDULE="$(state_get SCHEDULE)"; POLICY="$(state_get ALERT_POLICY)"; CHANNEL="$(state_get ALERT_CHANNEL)"
    BUCKET_KIND="$(state_get BUCKET_KIND)"
    BACKFILL="$(state_get BACKFILL)"; REQUESTER_MODE="$(state_get REQUESTER_MODE)"
    resolve_secret_ids
}

# -- gateway sources (spec 147 Task 26a) -----------------------------------------------------------------------------
# The same commands as setup-ai-exporter.sh on AWS. A source is the GCS bucket LiteLLM's gcs_bucket logger writes to
# (GCS_BUCKET_NAME "bucket" or "bucket/folder"), in any project; the job's service account gets
# roles/storage.objectViewer on that bucket. The settings are kept in the stack's gateway state file (written by this
# script only, so no JSON parser is needed): GW_SOURCE_<name>=<its JSON>, GW_BUCKET_ / GW_PREFIX_<name>,
# GW_SCOPE_<name>_<provider> for the overlap check, and GW_MAP=<one account-map entry> lines. The job's
# AI_EXPORTER_CONFIG gets gateway_sources / gateway_account_map from them.
GW_STATE="" GW_NEXT=""
GW_LOGS="" GW_NAME="" GW_TYPE="" GW_BUCKET="" GW_PREFIX="" GW_NO_PERSON=""
ANT_WS="" ANT_KEYS="" ANT_ALL=false OAI_PROJ="" OAI_KEYS="" OAI_ALL=false
MAP_SOURCE="" MAP_PROVIDER="" MAP_ACCOUNT="" MAP_MODEL="" MAP_API="" MAP_KEY_ALIAS=""
GW_CONNECTIONS="" GW_AGENT_KEY="" GW_SLICE_KEYS=""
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

gw_get() { [ ! -f "$1" ] || sed -n "s/^$2=//p" "$1" | head -n 1; }  # gw_get <state file> <key>
gw_names() { [ ! -f "$1" ] || sed -n 's/^GW_SOURCE_\([a-z0-9-]*\)=.*/\1/p' "$1"; }
gw_drop() {  # gw_drop <state file> <name> [keep-map]: forget a source and (unless keep-map) its account-map entries
    local tmp map_rule="^GW_MAP={\"source\":\"$2\","
    [ "${3:-}" != keep-map ] || map_rule="^GW_SOURCE_$2="   # a pattern already dropped: every GW_MAP line stays
    tmp="$(private_file ai-exporter-state)"
    grep -v -e "^GW_SOURCE_$2=" -e "^GW_BUCKET_$2=" -e "^GW_PREFIX_$2=" -e "^GW_SCOPE_$2_" -e "$map_rule" "$1" > "$tmp" || true
    cat "$tmp" > "$1"; rm -f "$tmp"
}
gw_bucket_used() {  # gw_bucket_used <state file> <bucket>: some source still reads that bucket
    sed -n 's/^GW_BUCKET_[a-z0-9-]*=//p' "$1" 2>/dev/null | grep -qxF -- "$2"
}

gw_config() {  # the config's gateway part (', "gateway_sources": [...], ...'), or nothing when there are no sources
    local file="${GW_NEXT:-$GW_STATE}" sources="" maps="" name
    for name in $(gw_names "$file"); do sources+="${sources:+,}$(gw_get "$file" "GW_SOURCE_$name")"; done
    [ -n "$sources" ] || return 0
    maps="$(sed -n 's/^GW_MAP=//p' "$file" | paste -sd, -)"
    printf ', "gateway_sources": [%s], "gateway_account_map": [%s]' "$sources" "$maps"
}

gw_grant() {  # gw_grant <bucket>: the job may read that bucket's objects
    mutate_iam storage buckets add-iam-policy-binding "gs://$1" --member "serviceAccount:$(job_sa)" \
        --role roles/storage.objectViewer --condition=None \
        || die "could not let the job read the bucket $1: you need permission to change its IAM policy (Storage Admin on it)"
    log_done "the job may read gs://$1 (Storage Object Viewer)" "let the job read gs://$1 (Storage Object Viewer)"
}

gw_undo_grant() {  # the settings were not changed: remove the read access just given (no saved state records it)
    log_warn "the settings were not changed: removing the read access just given to gs://$GW_UNDO"
    gw_revoke "$GW_UNDO"
}

gw_revoke() {  # gw_revoke <bucket>: remove that read access again
    mutate storage buckets remove-iam-policy-binding "gs://$1" --member "serviceAccount:$(job_sa)" \
        --role roles/storage.objectViewer --condition=None > /dev/null \
        || log_warn "could not remove the job's read access to gs://$1: remove its Storage Object Viewer binding in the console"
}

gw_prepare() {  # gateway commands: the install and its settings
    [ -f "$PARAMS_STATE" ] || die "the settings of stack $STACK are missing ($PARAMS_STATE): run install again with the same options"
    [ -n "$BACKFILL" ] && [ -n "$REQUESTER_MODE" ] \
        || die "the state of stack $STACK predates gateway sources: run install again with the same options first"
    WORKDIR="$(mktemp -d)"
    check_gcloud
}

gw_commit() {  # gw_commit <new state file> <what was done> <what a dry run would do>: the job's new settings, saved
    GW_NEXT="$1"
    local env; env="$(private_file ai-exporter-env)"
    write_env_file "$env"
    if $DRY_RUN; then sed 's/^/  (dry run)   env /' "$env"; fi
    log_step "updating the settings of the job $(job_name) (its code is unchanged)"
    mutate run jobs update "$(job_name)" --region "$REGION" --env-vars-file "$(gc_path "$env")" > /dev/null \
        || die "could not update the settings of the job $(job_name)"
    if $DRY_RUN; then log_done "" "$3"; return 0; fi
    (umask 077; cp "$env" "$PARAMS_STATE"; cat "$1" > "$GW_STATE")
    log_done "$2" "$3"
}

gw_finish() {
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "the next run reads the gateway logs; see ./setup-ai-exporter-gcp.sh status --stack $STACK afterwards (the run log's gateway section)"
}

gw_only_name() {  # the name of the only source; empty when there are none or several
    local names; names="$(gw_names "$GW_STATE")"
    [ "$(grep -c . <<< "$names")" -ne 1 ] || echo "$names"
}

cmd_gateway_source() {  # add-gateway-source / set-gateway-source
    local mode="$1"
    load_state
    if [ -n "$GW_LOGS" ]; then   # --logs gs://bucket/folder is --bucket and --prefix in one
        [ -z "$GW_BUCKET$GW_PREFIX" ] || usage_error "give --logs, or --bucket and --prefix, not both"
        [[ "$GW_LOGS" =~ ^gs://([^/]+)(/(.*[^/]))?/*$ ]] || usage_error "--logs must be gs://<bucket> or gs://<bucket>/<folder> (got '$GW_LOGS')"
        GW_BUCKET="${BASH_REMATCH[1]}"; GW_PREFIX="${BASH_REMATCH[3]}"
    fi
    [ "$mode" = add ] || GW_NAME="${GW_NAME:-$(gw_only_name)}"
    if [ -z "$GW_TYPE" ]; then
        GW_TYPE="litellm"; [ -z "$GW_CONNECTIONS" ] || GW_TYPE="langfuse"
        [ "$mode" = add ] || [ -z "$GW_NAME" ] \
            || GW_TYPE="$(gw_get "$GW_STATE" "GW_SOURCE_$GW_NAME" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
    fi
    if [ "$mode" = add ] && [ -z "$GW_NAME" ]; then
        GW_NAME="${GW_TYPE//_/-}"
        [ -z "$(gw_get "$GW_STATE" "GW_SOURCE_$GW_NAME")" ] \
            || die "there is a gateway source $GW_NAME already: use set-gateway-source to change it, or --name <another name> to add a second one"
    fi
    [ -n "$GW_NAME" ] || usage_error "--name <name> is required: there is no source yet, or more than one (see list-gateway-sources)"
    check_value --name "$GW_NAME" '^[a-z0-9][a-z0-9-]{0,39}$' "lower-case letters, digits and '-', at most 40 characters"
    [[ "$GW_TYPE" =~ ^(litellm|langfuse|cloudpi_record)$ ]] || usage_error "--type must be litellm, langfuse or cloudpi_record (got '$GW_TYPE')"
    local lf_json=""
    if [ "$GW_TYPE" = langfuse ]; then
        [ -n "$GW_PREFIX" ] || usage_error "the export's folder is required for --type langfuse (--logs gs://<bucket>/<export prefix>/<Langfuse project id>, or --prefix)"
        lf_json="$(gw_langfuse_json)" || exit $?
    else
        [ -z "$GW_CONNECTIONS$GW_AGENT_KEY$GW_SLICE_KEYS" ] || usage_error "--connection, --agent-key and --slice-keys are for --type langfuse only"
    fi
    [ -n "$GW_BUCKET" ] || usage_error "--logs gs://<bucket>[/<folder>] is required: where the gateway writes its logs (LiteLLM's GCS_BUCKET_NAME)"
    check_value --bucket "$GW_BUCKET" '^[a-z0-9][a-z0-9_.-]{1,61}[a-z0-9]$' "a GCS bucket name (without gs:// or a folder: pass the folder as --prefix)"
    [ -z "$GW_PREFIX" ] || check_value --prefix "$GW_PREFIX" '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' "a folder like gateway-logs (no leading or trailing /)"
    [ -z "$GW_NO_PERSON" ] || check_value --no-person-ids "$GW_NO_PERSON" "$GW_ID_LIST" "a comma-separated list of ids"
    local ant oai
    ant="$(gw_scope_rule anthropic "$ANT_WS" "$ANT_KEYS" "$ANT_ALL")" || exit $?
    oai="$(gw_scope_rule openai "$OAI_PROJ" "$OAI_KEYS" "$OAI_ALL")" || exit $?
    if [ -z "$ant$oai" ] && [ "$mode" = set ]; then   # no scope given: keep the one it has, never widen it silently
        ant="$(gw_get "$GW_STATE" "GW_SCOPE_${GW_NAME}_anthropic")"; oai="$(gw_get "$GW_STATE" "GW_SCOPE_${GW_NAME}_openai")"
    elif [ -z "$ant$oai" ]; then                       # every bill line of the providers the logs can name
        ant="all"; oai="all"
        if [ "$GW_TYPE" = langfuse ]; then
            [[ ",$GW_CONNECTIONS," == *"=anthropic,"* ]] || ant=""
            [[ ",$GW_CONNECTIONS," == *"=openai,"* ]] || oai=""
        fi
        log_info "these logs split every bill line of:${oai:+ OpenAI}${ant:+ Anthropic}"
    fi
    local exists; exists="$(gw_get "$GW_STATE" "GW_SOURCE_$GW_NAME")"
    [ "$mode" = add ] && [ -n "$exists" ] && die "a gateway source $GW_NAME already exists: use set-gateway-source to change it"
    [ "$mode" = set ] && [ -z "$exists" ] && die "there is no gateway source $GW_NAME: use add-gateway-source"
    if [ "$mode" = set ]; then   # an account map matches on its kind's own fields: keep the kind while it has one
        local old_type; old_type="$(printf '%s' "$exists" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
        if [ "$old_type" != "$GW_TYPE" ] && { [ "$old_type" = langfuse ] || [ "$GW_TYPE" = langfuse ]; } \
            && grep -q "^GW_MAP={\"source\":\"$GW_NAME\"," "$GW_STATE"; then
            die "$GW_NAME has account-map entries for a $old_type source: to make it a $GW_TYPE source, remove it (remove-gateway-source) and add it again"
        fi
    fi
    gw_prepare
    query storage buckets describe "gs://$GW_BUCKET" --format='value(name)' > /dev/null 2>&1 \
        || die "the bucket $GW_BUCKET was not found, or $ACCOUNT may not see it"
    [ -n "$(first_file "$GW_BUCKET" "${GW_PREFIX:+$GW_PREFIX/}")" ] \
        || log_warn "no log files seen at gs://$GW_BUCKET/${GW_PREFIX:+$GW_PREFIX/} (or you may not list that bucket): check the bucket and folder"
    local old_bucket new name other p
    old_bucket="$(gw_get "$GW_STATE" "GW_BUCKET_$GW_NAME")"
    new="$(private_file ai-exporter-state)"; [ ! -f "$GW_STATE" ] || cat "$GW_STATE" > "$new"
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
    json="{\"name\":\"$GW_NAME\",\"type\":\"$GW_TYPE\",\"storage\":\"gcs\",\"bucket\":\"$GW_BUCKET\",\"prefix\":\"$GW_PREFIX\",\"scope\":{$scope}"
    [ -z "$GW_NO_PERSON" ] || json+=",\"no_person_ids\":$(json_list "$GW_NO_PERSON")"
    [ -z "$lf_json" ] || json+=",\"langfuse\":$lf_json"
    json+="}"
    { echo "GW_SOURCE_$GW_NAME=$json"; echo "GW_BUCKET_$GW_NAME=$GW_BUCKET"; echo "GW_PREFIX_$GW_NAME=$GW_PREFIX"
      [ -z "$ant" ] || echo "GW_SCOPE_${GW_NAME}_anthropic=$ant"
      [ -z "$oai" ] || echo "GW_SCOPE_${GW_NAME}_openai=$oai"; } >> "$new"
    gw_grant "$GW_BUCKET"                # first, so the first run with the new settings may already read
    if ! gw_bucket_used "$GW_STATE" "$GW_BUCKET" 2>/dev/null; then GW_UNDO="$GW_BUCKET"; ON_FAIL=gw_undo_grant; fi
    local done_word="added"; [ "$mode" = add ] || done_word="changed"
    gw_commit "$new" "gateway source $GW_NAME $done_word" "$mode the gateway source $GW_NAME"
    ON_FAIL=""
    if [ -n "$old_bucket" ] && [ "$old_bucket" != "$GW_BUCKET" ] && ! gw_bucket_used "$new" "$old_bucket"; then
        gw_revoke "$old_bucket"
    fi
    gw_finish
}

cmd_remove_gateway_source() {
    load_state
    GW_NAME="${GW_NAME:-$(gw_only_name)}"
    [ -n "$GW_NAME" ] || usage_error "--name <name> is required"
    [ -n "$(gw_get "$GW_STATE" "GW_SOURCE_$GW_NAME")" ] || die "there is no gateway source $GW_NAME (see list-gateway-sources)"
    gw_prepare
    local new bucket; bucket="$(gw_get "$GW_STATE" "GW_BUCKET_$GW_NAME")"
    new="$(private_file ai-exporter-state)"; cat "$GW_STATE" > "$new"
    gw_drop "$new" "$GW_NAME"
    gw_commit "$new" "gateway source $GW_NAME removed (its logs are no longer read)" "remove the gateway source $GW_NAME"
    if [ -n "$bucket" ] && ! gw_bucket_used "$new" "$bucket"; then gw_revoke "$bucket"; fi
    gw_finish
}

cmd_add_account_map() {
    load_state
    [ -n "$(gw_get "$GW_STATE" "GW_SOURCE_$MAP_SOURCE")" ] || die "--source must name a gateway source (see list-gateway-sources)"
    [[ "$MAP_PROVIDER" =~ ^(anthropic|openai)$ ]] || usage_error "--provider must be anthropic or openai"
    [ -n "$MAP_ACCOUNT" ] || usage_error "--account <workspace or project id> is required"
    check_value --account "$MAP_ACCOUNT" '^[A-Za-z0-9_.:-]+$' "a workspace or project id"
    local match="" v kind
    kind="$(gw_get "$GW_STATE" "GW_SOURCE_$MAP_SOURCE" | sed -n 's/^{"name":"[^"]*","type":"\([^"]*\)".*/\1/p')"
    if [ "$kind" = langfuse ]; then
        [ -z "$MAP_MODEL$MAP_API$MAP_KEY_ALIAS" ] || usage_error "$MAP_SOURCE is a langfuse source: match its calls with --connection <LLM connection name>"
        [ -n "$GW_CONNECTIONS" ] || usage_error "give what to match: --connection <LLM connection name> ($MAP_SOURCE is a langfuse source)"
        check_value --connection "$GW_CONNECTIONS" "$GW_CONN_NAME" "one Langfuse LLM connection name"
        gw_get "$GW_STATE" "GW_SOURCE_$MAP_SOURCE" | grep -qF "\"$GW_CONNECTIONS\":\"$MAP_PROVIDER\"" \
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
    if [ -f "$GW_STATE" ] && grep -qxF -- "$entry" "$GW_STATE"; then
        log_info "this account map entry is already there; nothing to change"
        return 0
    fi
    gw_prepare
    local new; new="$(private_file ai-exporter-state)"; cat "$GW_STATE" > "$new"
    echo "$entry" >> "$new"
    gw_commit "$new" "account map entry added for $MAP_SOURCE" "add an account map entry for $MAP_SOURCE"
    gw_finish
}

cmd_list_gateway_sources() {
    load_state
    local name any=false prefix
    for name in $(gw_names "$GW_STATE"); do
        any=true; prefix="$(gw_get "$GW_STATE" "GW_PREFIX_$name")"
        echo "$name: $(gw_get "$GW_STATE" "GW_SOURCE_$name" | sed -n 's/.*"type":"\([^"]*\)".*/\1/p') logs at gs://$(gw_get "$GW_STATE" "GW_BUCKET_$name")/${prefix:+$prefix/}"
        echo "    $(gw_get "$GW_STATE" "GW_SOURCE_$name")"
    done
    $any || { echo "no gateway sources (add one with add-gateway-source)"; return 0; }
    sed -n 's/^GW_MAP=/    account map: /p' "$GW_STATE"
}

gw_revoke_all() {  # uninstall: remove the job's read access to every log bucket before its service account goes
    [ -f "$GW_STATE" ] || return 0
    local bucket
    for bucket in $(sed -n 's/^GW_BUCKET_[a-z0-9-]*=//p' "$GW_STATE" | sort -u); do gw_revoke "$bucket"; done
}

# -- commands --------------------------------------------------------------------------------------------------------
# Releases before 0.5.0 wrote the FOCUS files to <prefix>/org=<id>/; newer ones write to <prefix>/.
writes_org_folder() { [[ "$1" =~ ^ai-exporter-0\.([0-4]\.|5\.0\.dev1$) ]]; }
warn_new_folder() {  # warn_new_folder <release before>: the files move, and CloudPi must be told
    writes_org_folder "$1" && ! writes_org_folder "$RELEASE" || return 0
    log_warn "from this release the FOCUS files go to $OUTPUT_PREFIX/, no longer to $OUTPUT_PREFIX/org=<id>/. Change the folder in CloudPi to $OUTPUT_PREFIX, or its costs stop updating. Months collected before stay in the old folder: see 'Upgrading from a release before 0.5.0' in AI-BILLING-EXPORTER.md"
}

cmd_install() {
    local before=""; [ ! -f "$STATE_FILE" ] || before="$(state_get RELEASE)"
    [ -n "$RELEASE" ] || usage_error "--release <tag> is required"
    [ -n "$REGION" ] || usage_error "--region <region> is required, for example us-central1"
    check_value --region "$REGION" '^[a-z]+-[a-z]+[0-9]+$' "a Cloud Run region, for example us-central1"
    [[ ",$PROVIDERS," != *",aws-bedrock,"* ]] || usage_error "aws-bedrock is split by the AWS edition only (setup-ai-exporter.sh): its bill is in the AWS CUR"
    [[ "$PROVIDERS" =~ ^(anthropic|openai)(,(anthropic|openai))?$ ]] || usage_error "--providers must be anthropic, openai or anthropic,openai (got '$PROVIDERS')"
    check_value --backfill-months "$BACKFILL" '^([0-9]|[1-9][0-9]|1[01][0-9]|120)$' "a whole number from 0 to 120"
    check_value --requester-mode "$REQUESTER_MODE" '^(full|hashed)$' "full or hashed"
    check_value --schedule "$SCHEDULE" '^[0-9*/,-]+( [0-9A-Za-z*/,?-]+){4}$' "a cron expression with five fields, for example \"0 6 * * *\""
    check_value --output-prefix "$OUTPUT_PREFIX" '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$' "a folder name"
    [ -z "$CLOUDPI_SA" ] || check_value --cloudpi-service-account "$CLOUDPI_SA" '^[a-z][a-z0-9-]{4,29}@[a-z0-9.-]+\.iam\.gserviceaccount\.com$' "a service account e-mail"
    [ -z "$ALARM_EMAIL" ] || check_value --alarm-email "$ALARM_EMAIL" '^[^@[:space:]"]+@[^@[:space:]"]+\.[^@[:space:]"]+$' "an e-mail address"
    need_tool curl
    WORKDIR="$(mktemp -d)"
    check_gcloud
    if [ -f "$STATE_FILE" ]; then
        [ "$(state_get PROJECT)" = "$PROJECT" ] || die "the stack $STACK is already installed in project $(state_get PROJECT): use --stack <another name> for a second install"
        POLICY="$(state_get ALERT_POLICY)"; CHANNEL="$(state_get ALERT_CHANNEL)"
    fi
    [ -f "$STATE_FILE" ] || ! writes_org_folder "$RELEASE" || die "release $RELEASE is too old for this script. Use ai-exporter-0.5.0 or newer"
    choose_bucket
    # Ask for the keys now, so a missing key stops the install before anything is created.
    if provider_on anthropic; then ANTHROPIC_KEY="$(read_key anthropic)"; fi
    if provider_on openai; then OPENAI_KEY="$(read_key openai)"; fi
    resolve_secret_ids
    fetch_release "$RELEASE"
    log_step "enabling the APIs the exporter needs"
    mutate services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com \
        cloudscheduler.googleapis.com secretmanager.googleapis.com monitoring.googleapis.com iam.googleapis.com \
        storage.googleapis.com > /dev/null || die "could not enable the APIs (is billing turned on for $PROJECT?)"
    ensure_service_account "${STACK}-job" "AI billing exporter: the job"
    ensure_service_account "${STACK}-sched" "AI billing exporter: starts the job"
    ensure_bucket
    local p
    for p in anthropic openai; do
        if provider_on "$p"; then ensure_secret "$p"; fi
    done
    [ -z "$ANTHROPIC_KEY" ] || store_key anthropic "$ANTHROPIC_KEY"
    [ -z "$OPENAI_KEY" ] || store_key openai "$OPENAI_KEY"
    ANTHROPIC_KEY="" OPENAI_KEY=""
    local env; env="$(private_file ai-exporter-env)"
    write_env_file "$env"
    if $DRY_RUN; then sed 's/^/  (dry run)   env /' "$env"; fi
    deploy_job "$env"
    $DRY_RUN || (umask 077; cp "$env" "$PARAMS_STATE")
    ensure_schedule
    ensure_alert
    save_state
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "installed. Files go to gs://$OUTPUT_BUCKET/$OUTPUT_PREFIX/ every day at \"$SCHEDULE\" UTC."
    log_info "for CloudPi's onboarding screen: bucket $OUTPUT_BUCKET, folder $OUTPUT_PREFIX${CLOUDPI_SA:+, read by $CLOUDPI_SA}"
    warn_new_folder "$before"
    log_info "start a run now with: ./setup-ai-exporter-gcp.sh run-now --stack $STACK"
}

cmd_upgrade() {
    [ -n "$POSITIONAL" ] || usage_error "upgrade needs the release tag: ./setup-ai-exporter-gcp.sh upgrade <tag>"
    load_state
    local before="$RELEASE"
    [ -f "$PARAMS_STATE" ] || die "the settings of stack $STACK are missing ($PARAMS_STATE): run install again with the same options"
    need_tool curl
    WORKDIR="$(mktemp -d)"
    check_gcloud
    fetch_release "$POSITIONAL"
    deploy_job "$PARAMS_STATE"           # the same environment (settings) as installed; only the code changes
    save_state
    warn_new_folder "$before"
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "upgraded to $RELEASE"
}

cmd_set_key() {
    local provider="$POSITIONAL"
    [[ "$provider" =~ ^(anthropic|openai)$ ]] || usage_error "set-key needs the provider: anthropic or openai"
    load_state
    provider_on "$provider" || die "$provider is not turned on in this install"
    local key
    key="$(read_key "$provider")"
    WORKDIR="$(mktemp -d)"
    need_tool gcloud
    store_key "$provider" "$key"
}

cmd_run_now() {
    load_state
    need_tool gcloud
    # No argument: the job runs today's plan, exactly as the daily schedule starts it.
    mutate run jobs execute "$(job_name)" --region "$REGION" --async > /dev/null \
        || die "could not start a run of the job $(job_name)"
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "run started; see ./setup-ai-exporter-gcp.sh status --stack $STACK in a few minutes"
}

cmd_status() {
    load_state
    need_tool gcloud
    echo "job:      $(job_name) in $REGION, project $PROJECT"
    echo "release:  $RELEASE"
    echo "files:    gs://$OUTPUT_BUCKET/$OUTPUT_PREFIX/"
    echo "last executions:"
    query run jobs executions list --job "$(job_name)" --region "$REGION" --limit 3 \
        --format='table(name,status.completionTime,status.succeededCount,status.failedCount)' 2>/dev/null || true
    local runs latest names name
    runs="$(query storage ls "gs://$OUTPUT_BUCKET/$OUTPUT_PREFIX/_runs/" 2>/dev/null || true)"
    latest="$(printf '%s\n' "$runs" | grep '/$' | sort | tail -n 1 || true)"
    if [ -z "$latest" ]; then echo "last run: none yet"; return 0; fi
    echo "last run: ${latest%/}"
    # A run writes one log per provider-month: show them all, so a failure is never hidden behind a newer success.
    names="$(query storage ls "$latest" 2>/dev/null | grep '\.json$' || true)"
    for name in $names; do
        echo "--- ${name##*/}"
        query storage cat "$name" 2>/dev/null || true
        echo
    done
}

cmd_uninstall() {
    load_state
    need_tool gcloud
    WORKDIR="$(mktemp -d)"
    local what="the exporter stack $STACK in project $PROJECT" answer p
    # Only a bucket an older release created for this stack may ever be deleted: its label says so.
    if $DELETE_DATA; then
        local owner; owner="$(query storage buckets describe "gs://$OUTPUT_BUCKET" --format='value(labels.managed-by)' 2>/dev/null || true)"
        { [ "$BUCKET_KIND" != existing ] && [ "$owner" = "$STACK" ]; } \
            || die "the bucket $OUTPUT_BUCKET is your own (or not labelled as this install's), so this script will not delete it: nothing was deleted. Uninstall without --delete-data, then delete the folder $OUTPUT_PREFIX/ in it yourself if you no longer need it"
    fi
    $DELETE_DATA && what="$what AND the bucket $OUTPUT_BUCKET with every FOCUS file (this cannot be undone)"
    if ! $ASSUME_YES; then
        [ -t 0 ] || die "uninstall deletes $what: confirm by running it in a terminal, or add --yes"
        read -r -p "Delete $what? Type yes: " answer
        [ "$answer" = "yes" ] || die "not deleted"
    fi
    log_step "deleting stack $STACK"
    gw_revoke_all
    mutate scheduler jobs delete "$(scheduler_job)" --location "$REGION" > /dev/null 2>&1 || true
    mutate run jobs delete "$(job_name)" --region "$REGION" > /dev/null 2>&1 || true
    if $DRY_RUN; then
        log_done "" "delete the failed-run alert"
    else
        if [ -n "$POLICY" ] && ! monitoring DELETE "${POLICY#projects/*/}" > /dev/null 2>&1; then
            log_warn "the alert policy $POLICY could not be deleted; delete it in Cloud Monitoring"
        fi
        if [ -n "$CHANNEL" ] && ! monitoring DELETE "${CHANNEL#projects/*/}" > /dev/null 2>&1; then
            log_warn "the notification channel $CHANNEL could not be deleted; delete it in Cloud Monitoring"
        fi
    fi
    for p in anthropic openai; do
        if provider_on "$p"; then   # only a secret this install created
            if [ "$(secret_owner "$(secret_id "$p")")" = "$STACK" ]; then
                mutate secrets delete "$(secret_id "$p")" > /dev/null 2>&1 || true
            else
                log_warn "the secret $(secret_id "$p") is not this install's (label managed-by); left as it is"
            fi
        fi
    done
    if $DELETE_DATA; then
        mutate storage rm --recursive "gs://$OUTPUT_BUCKET" > /dev/null || die "could not delete the bucket $OUTPUT_BUCKET"
    else
        local job_role="roles/storage.objectAdmin"; [ "$BUCKET_KIND" != existing ] || job_role="roles/storage.objectUser"
        mutate storage buckets remove-iam-policy-binding "gs://$OUTPUT_BUCKET" --member "serviceAccount:$(job_sa)" \
            --role "$job_role" --all > /dev/null 2>&1 || log_warn "could not remove the job's access to gs://$OUTPUT_BUCKET: remove its binding in the console"
        log_info "the bucket $OUTPUT_BUCKET and its FOCUS files are kept, readable as before by CloudPi"
    fi
    mutate iam service-accounts delete "$(job_sa)" > /dev/null 2>&1 || true
    mutate iam service-accounts delete "$(scheduler_sa)" > /dev/null 2>&1 || true
    mutate projects remove-iam-policy-binding "$PROJECT" --member "serviceAccount:$(build_sa)" \
        --role roles/cloudbuild.builds.builder --condition=None > /dev/null 2>&1 || true
    mutate iam service-accounts delete "$(build_sa)" > /dev/null 2>&1 || true
    log_info "the job's images in Artifact Registry (repository cloud-run-source-deploy) are kept; delete them there if no longer needed"
    $DRY_RUN || rm -f "$STATE_FILE" "$PARAMS_STATE" "$GW_STATE"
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
            --region) need_value "$@"; REGION="$2"; shift 2 ;;
            --project) need_value "$@"; PROJECT="$2"; shift 2 ;;
            --providers) need_value "$@"; PROVIDERS="$2"; shift 2 ;;
            --stack) need_value "$@"; STACK="$2"; shift 2 ;;
            --backfill-months) need_value "$@"; BACKFILL="$2"; shift 2 ;;
            --requester-mode) need_value "$@"; REQUESTER_MODE="$2"; shift 2 ;;
            --schedule) need_value "$@"; SCHEDULE="$2"; shift 2 ;;
            --alarm-email) need_value "$@"; ALARM_EMAIL="$2"; shift 2 ;;
            --output-bucket) need_value "$@"; OUTPUT_BUCKET="$2"; shift 2 ;;
            --output-prefix) need_value "$@"; OUTPUT_PREFIX="$2"; PREFIX_GIVEN=1; shift 2 ;;
            --cloudpi-service-account) need_value "$@"; CLOUDPI_SA="$2"; shift 2 ;;
            --expect-sha256) need_value "$@"; EXPECT_SHA="$2"; shift 2 ;;
            --logs) need_value "$@"; GW_LOGS="$2"; shift 2 ;;
            --name) need_value "$@"; GW_NAME="$2"; shift 2 ;;
            --type) need_value "$@"; GW_TYPE="$2"; shift 2 ;;
            --bucket) need_value "$@"; GW_BUCKET="$2"; shift 2 ;;
            --prefix) [ $# -ge 2 ] || usage_error "--prefix needs a value"; GW_PREFIX="$2"; shift 2 ;;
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
            --dry-run) DRY_RUN=true; shift ;;
            --yes) ASSUME_YES=true; shift ;;
            --delete-data) DELETE_DATA=true; shift ;;
            -h|--help) usage; exit 0 ;;
            -*) usage_error "unknown option '$1'" ;;
            *) [ -z "$POSITIONAL" ] || usage_error "unexpected argument '$1'"; POSITIONAL="$1"; shift ;;
        esac
    done
    # A GCP service account id is 6-30 characters: <stack>-sched must fit.
    check_value --stack "$STACK" '^[a-z][a-z0-9-]{0,22}[a-z0-9]$' "lowercase letters, digits and '-', at most 24 characters"
    [ -z "$EXPECT_SHA" ] || check_value --expect-sha256 "$EXPECT_SHA" '^[0-9a-f]{64}$' "a SHA-256 (64 lowercase hex characters)"
    local base="${AI_EXPORTER_STATE_DIR:-$SCRIPT_DIR}/.cloudpi-ai-exporter-gcp.$STACK"
    STATE_FILE="$base.state"; PARAMS_STATE="$base.params.state"; GW_STATE="$base.gateway.state"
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
