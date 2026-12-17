#!/bin/bash
# =============================================================================
# CloudPi - AI billing exporter setup, Azure edition
# =============================================================================
# Installs the AI billing exporter in YOUR Azure subscription: one Azure Function (Flex Consumption) that collects
# Anthropic (Claude) and OpenAI cost and usage every day, converts it to FOCUS 1.5 and writes it to a storage
# account you already have. The same exporter and the same commands as setup-ai-exporter.sh on AWS. See AI-BILLING-EXPORTER.md.
#
#   ./setup-ai-exporter-azure.sh install --release ai-exporter-0.5.0 --location eastus \
#       --container https://acmebilling.blob.core.windows.net/billing
#   ./setup-ai-exporter-azure.sh upgrade ai-exporter-0.4.1
#   ./setup-ai-exporter-azure.sh set-key openai        # store a new admin key (key rotation)
#   ./setup-ai-exporter-azure.sh run-now               # start today's run now
#   ./setup-ai-exporter-azure.sh status
#   ./setup-ai-exporter-azure.sh uninstall [--delete-data]
#   ./setup-ai-exporter-azure.sh add-gateway-source \
#       --logs https://acmellmlogs.blob.core.windows.net/litellm-logs     # cost per team / user from LiteLLM's logs
#
# Everything is one Azure deployment stack (--stack) in one resource group: the template from the release
# (ai-exporter-azure-template.json) creates the storage, Key Vault, function app, identity, roles and alert. The release
# files are downloaded into ./ai-exporter/<tag> and checked against the SHA-256s in its manifest before use (pin them
# with --expect-sha256 / --expect-template-sha256 obtained from CloudPi through another channel).
# Admin keys go to Key Vault only through private temporary files: never on a command line, never in a log, never in
# the state file. They are read from a hidden prompt (or ANTHROPIC_ADMIN_KEY / OPENAI_ADMIN_KEY).
# Each stack has its own state files (.cloudpi-ai-exporter-azure.<stack>.state, .params.state and .gateway.state: ids
# and settings).
# Needs: the Azure CLI 2.64 or newer, signed in (az login) with Owner (or Contributor + User Access Administrator) on
# the resource group, curl, sha256sum (or shasum).
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_ROOT="${AI_EXPORTER_DIR:-$SCRIPT_DIR/ai-exporter}"
STATE_FILE="" PARAMS_STATE=""   # one pair per stack, set in main once --stack is known
RELEASE_BASE="${AI_EXPORTER_RELEASE_BASE:-https://github.com/PurpleDataInc-TX/cloudpi/releases/download}"
MIN_AZ_VERSION="2.64.0"
KEY_RETRIES="${AI_EXPORTER_KEY_RETRIES:-12}" KEY_RETRY_SECONDS="${AI_EXPORTER_KEY_RETRY_SECONDS:-10}"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

DRY_RUN=false ASSUME_YES=false DELETE_DATA=false
STACK="cloudpi-ai-exporter" RESOURCE_GROUP="" LOCATION="" SUBSCRIPTION="" RELEASE="" OLD_ORG_ID=""
PROVIDERS="anthropic,openai" BACKFILL=2 REQUESTER_MODE="full" SCHEDULE="0 0 6 * * *" ALARM_EMAIL=""
OUTPUT_ACCOUNT="" OUTPUT_CONTAINER="" OUTPUT_PREFIX="ai-billing" PREFIX_GIVEN="" CLOUDPI_PRINCIPAL="" POSITIONAL=""
# your own storage account for the FOCUS files (empty: an older release's stack, which made one of its own)
EXISTING_ACCOUNT="" EXISTING_URL="" OUTPUT_CONTAINER_ID=""
EXPECT_SHA="" EXPECT_TEMPLATE_SHA="" ZIP_PATH="" TEMPLATE_PATH="" ZIP_SHA="" WORKDIR=""
ANTHROPIC_KEY="" OPENAI_KEY=""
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
usage_error() { log_error "$1"; echo "Run ./setup-ai-exporter-azure.sh --help for the options." >&2; exit 2; }

# Every az call names the subscription (never the CLI's changing default). Reads change nothing and always run;
# anything that changes Azure goes through `mutate`, which a dry run only prints.
# (MSYS_NO_PATHCONV: Git Bash on Windows would turn a resource id, /subscriptions/..., into a Windows path)
az_sub() { MSYS_NO_PATHCONV=1 az "$@" --subscription "$SUBSCRIPTION"; }
query() { az_sub "$@"; }
mutate() {
    if $DRY_RUN; then echo "  (dry run) az $* --subscription $SUBSCRIPTION"; return 0; fi
    az_sub "$@"
}

usage() {
    cat <<'EOF'
Usage: ./setup-ai-exporter-azure.sh <command> [options]

Commands
  install            deploy the exporter (Key Vault, function app, daily timer, alert); writes to your own storage account
  upgrade <tag>      move the function to another release; settings and keys stay as they are
  set-key <provider> store a new admin key for anthropic or openai (key rotation)
  run-now            start a run now instead of waiting for the daily timer
  status             the stack's status and the newest run logs
  uninstall          delete everything; your storage account and its FOCUS files are kept

Gateway sources (split each bill line per team / user by LLM-gateway logs; see AI-BILLING-EXPORTER.md)
  add-gateway-source     read a gateway's logs: --logs https://<account>.blob.core.windows.net/<container>[/<folder>]
                         (LiteLLM's AZURE_STORAGE_ACCOUNT_NAME and AZURE_STORAGE_FILE_SYSTEM)
                         It is a LiteLLM source that splits every OpenAI and Anthropic bill line. Only if you need it:
                           --name <name>   for a second gateway (default: the type)
                           --type litellm|langfuse|cloudpi_record
                           a narrower scope, one per provider (needed with two gateways):
                             --openai-projects <ids> | --openai-keys <ids> | --openai-all
                             --anthropic-workspaces <ids> | --anthropic-keys <ids> | --anthropic-all
                         optional: --no-person-ids <ids>, --log-subscription <id> (the log account is in another
                         subscription)
                         The function gets Storage Blob Data Reader on that container only: you need Owner or User
                         Access Administrator on the log storage account.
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
  These redeploy the installed release's template with the new gateway settings, and keep the other settings.

Install options
  --release <tag>              REQUIRED. GitHub Release of cloudpi to install, for example ai-exporter-0.4.0
  --container <url>            your existing storage container for the FOCUS files, in this subscription, for example
                               https://acmebilling.blob.core.windows.net/billing (asked for if left out; or
                               --storage-account <name> --container <name>). The script never creates that account or
                               container, changes its settings or deletes it; it only gives the function access to
                               the container, so you need Owner or User Access Administrator on it
  --location <region>          REQUIRED for a new resource group. Azure region, for example eastus; it must offer
                               Flex Consumption (az functionapp list-flexconsumption-locations)
  --resource-group <name>      resource group to install into (default: the stack name); created if missing
  --subscription <id>          subscription (default: the Azure CLI's current one)
  --providers <list>           anthropic,openai (default), anthropic or openai
  --stack <name>               deployment stack name (default cloudpi-ai-exporter)
  --backfill-months <n>        whole months before this one to collect once (default 2: 3 months with this one)
  --requester-mode <mode>      full (user ids, names, e-mails; default; CloudPi needs it) or hashed
  --schedule <expression>      daily timer, NCRONTAB with seconds, UTC (default "0 0 6 * * *")
  --alarm-email <address>      e-mail told when a run fails
  --output-prefix <prefix>     folder in that container (default ai-billing)
  --cloudpi-principal-id <id>  object id of the service principal CloudPi reads the files with (read-only access)
  --expect-sha256 <sha256>     install/upgrade only a function package with this SHA-256 (from CloudPi)
  --expect-template-sha256 <sha256>
                               install/upgrade only a template with this SHA-256 (use both pins together)

General options
  --dry-run                    print what would change, change nothing
  --yes                        do not ask (uninstall)
  --delete-data                uninstall: also delete the storage account, only if an older release created it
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
az_path() {  # a path the Azure CLI can open: on Windows (Git Bash) the CLI is a Windows program
    if command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi
}
version_at_least() {  # version_at_least <have> <want>: dotted numbers
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" = "$2" ]
}

# -- release files ---------------------------------------------------------------------------------------------------
# Downloads release <tag> into $WORK_ROOT/<tag> and checks the Azure package and template against the manifest.
fetch_release() {
    local tag="$1" base dir manifest zip_file template_file got want
    [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "release '$tag' is not a valid tag (for example ai-exporter-0.4.0)"
    base="$RELEASE_BASE/$tag"; dir="$WORK_ROOT/$tag"
    mkdir -p "$dir"
    log_info "downloading release $tag from $base"
    download "$base/ai-exporter-manifest.json" "$dir/ai-exporter-manifest.json"
    manifest="$dir/ai-exporter-manifest.json"
    [ "$(json_field "$manifest" tag)" = "$tag" ] || die "the manifest of release $tag names release '$(json_field "$manifest" tag)': the release files do not belong together"
    zip_file="$(json_field "$manifest" azure_zip_file)"; template_file="$(json_field "$manifest" azure_template_file)"
    [ -n "$zip_file" ] || die "release $tag has no Azure edition (its manifest has no azure_zip_file): use a newer release"
    [[ "$zip_file" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.zip$ ]] || die "the manifest of release $tag has no valid azure_zip_file"
    [[ "$template_file" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.json$ ]] || die "the manifest of release $tag has no valid azure_template_file"
    download "$base/$template_file" "$dir/$template_file"
    if [ -f "$dir/$zip_file" ] && [ "$(sha256_of "$dir/$zip_file")" = "$(json_field "$manifest" azure_zip_sha256)" ]; then
        log_info "$zip_file is already here and matches the release"
    else
        log_info "downloading $zip_file (about 45 MB)..."
        download "$base/$zip_file" "$dir/$zip_file"
    fi
    want="$(json_field "$manifest" azure_template_sha256)"; got="$(sha256_of "$dir/$template_file")"
    [ -n "$want" ] && [ "$got" = "$want" ] || die "the template is damaged: its SHA-256 is ${got:0:12}..., the release says ${want:0:12}... (download the release again)"
    if [ -n "$EXPECT_TEMPLATE_SHA" ] && [ "$got" != "$EXPECT_TEMPLATE_SHA" ]; then
        die "the release template (SHA-256 ${got:0:12}...) does not match --expect-template-sha256 ${EXPECT_TEMPLATE_SHA:0:12}...: nothing was installed"
    fi
    want="$(json_field "$manifest" azure_zip_sha256)"; got="$(sha256_of "$dir/$zip_file")"
    [ -n "$want" ] && [ "$got" = "$want" ] || die "the function package is damaged: its SHA-256 is ${got:0:12}..., the release says ${want:0:12}... (download the release again)"
    if [ -n "$EXPECT_SHA" ] && [ "$got" != "$EXPECT_SHA" ]; then
        die "the release package (SHA-256 ${got:0:12}...) does not match --expect-sha256 ${EXPECT_SHA:0:12}...: nothing was installed"
    fi
    ZIP_PATH="$dir/$zip_file"; TEMPLATE_PATH="$dir/$template_file"; ZIP_SHA="$want"; RELEASE="$tag"
    log_info "release $tag verified (package SHA-256 ${ZIP_SHA:0:12}...)"
}

# -- Azure -----------------------------------------------------------------------------------------------------------
DEPLOYER_ID="" DEPLOYER_TYPE=""
check_az() {
    need_tool az
    local version user_type user
    version="$(az version --query '"azure-cli"' --output tsv 2>/dev/null)" || die "the Azure CLI does not answer (az version)"
    version_at_least "$version" "$MIN_AZ_VERSION" || die "the Azure CLI is version $version; $MIN_AZ_VERSION or newer is needed (az upgrade)"
    if [ -z "$SUBSCRIPTION" ]; then
        SUBSCRIPTION="$(az account show --query id --output tsv 2>/dev/null)" || die "the Azure CLI is not signed in (run: az login)"
        [ -n "$SUBSCRIPTION" ] || die "the Azure CLI is not signed in (run: az login)"
    fi
    user="$(query account show --query user.name --output tsv)" || die "subscription $SUBSCRIPTION is not available to the signed-in account"
    user_type="$(query account show --query user.type --output tsv)"
    case "$user" in systemAssignedIdentity|userAssignedIdentity)
        die "the Azure CLI is signed in with a managed identity (az login --identity): sign in as a user or a service principal to install" ;;
    esac
    if [ "$user_type" = "servicePrincipal" ]; then
        DEPLOYER_TYPE="ServicePrincipal"; DEPLOYER_ID="$(az ad sp show --id "$user" --query id --output tsv)"
    else
        DEPLOYER_TYPE="User"; DEPLOYER_ID="$(az ad signed-in-user show --query id --output tsv)"
    fi
    [[ "$DEPLOYER_ID" =~ ^[0-9a-f-]{36}$ ]] || die "could not find the object id of $user in Entra ID"
    log_info "working as $user ($DEPLOYER_TYPE), subscription $SUBSCRIPTION"
}

stack_output() {  # stack_output <name>: empty when the stack or the output does not exist
    local value
    value="$(query stack group show --name "$STACK" --resource-group "$RESOURCE_GROUP" \
        --query "outputs.$1.value" --output tsv 2>/dev/null)" || return 0
    [ "$value" = "None" ] || echo "$value"
}

provider_on() { [[ ",$PROVIDERS," == *",$1,"* ]]; }

write_params() {  # write_params <file> [uninstalling]: the template's parameters (no secrets: the keys never go here)
    local file="$1" uninstalling="${2:-false}" ant=false oai=false
    provider_on anthropic && ant=true
    provider_on openai && oai=true
    {
        printf '{"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",\n'
        printf ' "contentVersion": "1.0.0.0", "parameters": {\n'
        printf '  "stackName": {"value": "%s"},\n' "$(json_escape "$STACK")"
        printf '  "location": {"value": "%s"},\n' "$(json_escape "$LOCATION")"
        # releases before 0.5.0 need their org id again whenever they are redeployed; newer ones have none
        if [ -n "$OLD_ORG_ID" ] && grep -q '"orgId"' "$TEMPLATE_PATH"; then printf '  "orgId": {"value": "%s"},\n' "$(json_escape "$OLD_ORG_ID")"; fi
        printf '  "enableAnthropic": {"value": %s},\n  "enableOpenAI": {"value": %s},\n' "$ant" "$oai"
        printf '  "backfillMonths": {"value": %s},\n' "$BACKFILL"
        printf '  "requesterMode": {"value": "%s"},\n' "$REQUESTER_MODE"
        printf '  "schedule": {"value": "%s"},\n' "$(json_escape "$SCHEDULE")"
        printf '  "outputAccountName": {"value": "%s"},\n' "$OUTPUT_ACCOUNT"
        printf '  "outputContainer": {"value": "%s"},\n' "$OUTPUT_CONTAINER"
        printf '  "outputPrefix": {"value": "%s"},\n' "$(json_escape "$OUTPUT_PREFIX")"
        if template_has_existing_account; then
            printf '  "existingOutputAccount": {"value": "%s"},\n' "$EXISTING_ACCOUNT"
            printf '  "existingOutputUrl": {"value": "%s"},\n' "$EXISTING_URL"
        fi
        printf '  "deployerObjectId": {"value": "%s"},\n' "$DEPLOYER_ID"
        printf '  "deployerPrincipalType": {"value": "%s"},\n' "$DEPLOYER_TYPE"
        printf '  "cloudPiPrincipalId": {"value": "%s"},\n' "$CLOUDPI_PRINCIPAL"
        printf '  "alarmEmail": {"value": "%s"},\n' "$(json_escape "$ALARM_EMAIL")"
        if template_has_gateway; then
            printf '  "gatewaySources": {"value": %s},\n' "$(gw_param sources)"
            printf '  "gatewayAccountMap": {"value": %s},\n' "$(gw_param map)"
        elif [ "$(gw_param sources)" != "[]" ]; then
            die "the release $RELEASE has no gateway support, but this install has gateway sources: use a release with gateway sources"
        fi
        printf '  "uninstalling": {"value": %s}\n }\n}\n' "$uninstalling"
    } > "$file"
}

template_has_existing_account() { grep -q '"existingOutputAccount"' "$TEMPLATE_PATH"; }
require_existing_account_support() {
    [ -z "$EXISTING_ACCOUNT" ] || template_has_existing_account \
        || die "release $RELEASE is too old for this script: it can't write to a storage account of yours. Use ai-exporter-0.5.0 or newer"
}

stack_storage() {  # the storage the stack itself manages, other than the function's own (aihost...): an older install's account
    # Fails when that cannot be read: "could not look" must never pass for "there is none". Asked with "list" first,
    # because it tells a missing stack (empty) from an error.
    local there ids
    if ! there="$(query stack group list --resource-group "$RESOURCE_GROUP" --query "[?name=='$STACK'].name" --output tsv)"; then
        if $DRY_RUN; then return 0; fi    # its resource group may not exist yet
        return 1
    fi
    [ -n "$there" ] || return 0
    ids="$(query stack group show --name "$STACK" --resource-group "$RESOURCE_GROUP" --query "resources[].id" --output tsv)" || return 1
    tr -d '\r' <<< "$ids" | grep -i '/providers/Microsoft\.Storage/storageAccounts/' | grep -vi '/storageAccounts/aihost' || true
}

deploy_stack() {  # deploy_stack [uninstalling]: create or update the deployment stack from the release template
    require_existing_account_support
    # A deployment stack deletes what its template no longer has: never drop an account with FOCUS files that way.
    if [ -n "$EXISTING_ACCOUNT" ]; then
        local managed; managed="$(stack_storage)" || die "could not check which storage the stack $STACK manages, so nothing was deployed: try again"
        [ -z "$managed" ] || die "the stack $STACK has a storage account of its own, which moving to $EXISTING_ACCOUNT would delete with its FOCUS files: use --stack <another name>. Nothing was deployed"
    fi
    local params; params="$(private_file ai-exporter-params)"
    write_params "$params" "${1:-false}"
    if $DRY_RUN; then sed -n 's/^  "\([A-Za-z]*\)": {"value": \(.*\)},*$/  (dry run)   parameter \1=\2/p' "$params"; fi
    log_step "deploying stack $STACK in resource group $RESOURCE_GROUP"
    mutate stack group create --name "$STACK" --resource-group "$RESOURCE_GROUP" \
        --template-file "$(az_path "$TEMPLATE_PATH")" --parameters "@$(az_path "$params")" \
        --action-on-unmanage deleteResources --deny-settings-mode none --yes --output none \
        || die "the stack deploy failed: see the deployment stack $STACK in the resource group $RESOURCE_GROUP in the Azure portal"
    if [ "${1:-false}" != "true" ] && ! $DRY_RUN; then (umask 077; cp "$params" "$PARAMS_STATE"); fi
}

# -- your storage account --------------------------------------------------------------------------------------------
# The account and container are yours: the script never creates them, changes their settings or deletes them, and they
# are not part of the deployment stack. It only adds and removes role assignments on that one container.
BLOB_ACCOUNT="" BLOB_CONTAINER="" BLOB_FOLDER=""
blob_location() {  # blob_location <flag> <url>: sets BLOB_ACCOUNT, BLOB_CONTAINER and BLOB_FOLDER
    if [[ "$2" =~ ^https://([a-z0-9]{3,24})\.(blob|dfs)\.[a-z0-9.-]+/([^/?]+)(/([^?]*[^/?]))?/*$ ]]; then
        BLOB_ACCOUNT="${BASH_REMATCH[1]}"; BLOB_CONTAINER="${BASH_REMATCH[3]}"; BLOB_FOLDER="${BASH_REMATCH[5]}"
    elif [[ "$2" =~ ^abfss?://([^/@]+)@([a-z0-9]{3,24})\.[a-z0-9.-]+(/(.*[^/]))?/*$ ]]; then
        BLOB_ACCOUNT="${BASH_REMATCH[2]}"; BLOB_CONTAINER="${BASH_REMATCH[1]}"; BLOB_FOLDER="${BASH_REMATCH[4]}"
    else
        usage_error "$1 must be https://<account>.blob.core.windows.net/<container> (got '${2%%\?*}')"
    fi
}

choose_storage() {  # sets EXISTING_ACCOUNT (or OUTPUT_ACCOUNT), EXISTING_URL, OUTPUT_CONTAINER and OUTPUT_CONTAINER_ID
    local account="${OUTPUT_ACCOUNT:-$GW_ACCOUNT}" container="${OUTPUT_CONTAINER:-$GW_CONTAINER}" current
    if [[ "$container" == *://* ]]; then
        blob_location --container "$container"
        [ -z "$account" ] || [ "$account" = "$BLOB_ACCOUNT" ] || usage_error "--storage-account and --container name different accounts"
        [ -z "$BLOB_FOLDER" ] || usage_error "--container must be a container without a folder: pass the folder as --output-prefix"
        account="$BLOB_ACCOUNT"; container="$BLOB_CONTAINER"
    fi
    current="$(stack_output outputAccountName)"
    if [ -n "$current" ]; then       # this stack is installed: its account, container and folders stay as they are
        local current_container; current_container="$(stack_output outputContainer)"
        { [ -z "$account" ] || [ "$account" = "$current" ]; } && { [ -z "$container" ] || [ "$container" = "$current_container" ]; } \
            || die "the stack $STACK already writes to $current/$current_container: leave out --container, or use --stack <another name> for a second install"
        account="$current"; container="$current_container"
        [ -n "$PREFIX_GIVEN" ] || OUTPUT_PREFIX="$(stack_output outputPrefix)"
        [ -n "$container" ] && [ -n "$OUTPUT_PREFIX" ] || die "could not read the settings of the stack $STACK in $RESOURCE_GROUP"
        if [ "$(stack_output outputAccountKind)" != existing ]; then   # an older release's stack: the account is its own
            OUTPUT_ACCOUNT="$account"; OUTPUT_CONTAINER="$container"
            return 0
        fi
    else
        if [ -z "$container" ] || [ -z "$account" ]; then
            [ -t 0 ] && [ -z "$container$account" ] || usage_error "--container https://<account>.blob.core.windows.net/<container> is required: your storage container for the billing files"
            read -r -p "Storage container for the billing files, https://<account>.blob.core.windows.net/<container> (it must exist already): " container
            blob_location --container "$container"
            [ -z "$BLOB_FOLDER" ] || usage_error "give the container without a folder (pass the folder as --output-prefix)"
            account="$BLOB_ACCOUNT"; container="$BLOB_CONTAINER"
        fi
    fi
    check_value --storage-account "$account" '^[a-z0-9]{3,24}$' "a storage account name (3-24 lowercase letters and digits)"
    check_value --container "$container" '^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])$' "a container name (lowercase letters, digits, '-')"
    local info id="" url="" hns="" firewall="" group
    info="$(query storage account show --name "$account" --query "[[id,primaryEndpoints.blob,to_string(isHnsEnabled),to_string(networkRuleSet.defaultAction)]]" --output tsv 2>/dev/null | tr -d '\r')" || info=""
    IFS=$'\t' read -r id url hns firewall <<< "$info"
    [[ "$id" =~ ^/subscriptions/[^/]+/resourceGroups/([^/]+)/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$ && "$url" == https://* ]] \
        || die "cannot use the storage account $account: it must exist already in subscription $SUBSCRIPTION, and you must be allowed to see it. Nothing was deployed"
    group="${BASH_REMATCH[1]}"
    query storage container-rm show --storage-account "$account" --resource-group "$group" --name "$container" --output none > /dev/null 2>&1 \
        || die "the storage account $account has no container $container (or you may not see it): it must exist already. Nothing was deployed"
    [ "$hns" = true ] || log_warn "the storage account $account is not Data Lake Gen2 (its hierarchical namespace is off): CloudPi reads the files as abfss://, which may need it. Best use an account that has it on"
    [ "$firewall" != Deny ] || log_warn "the storage account $account has its firewall on: the function can write to it only if the firewall lets it in"
    EXISTING_ACCOUNT="$account"; EXISTING_URL="$url"; OUTPUT_ACCOUNT=""; OUTPUT_CONTAINER="$container"
    OUTPUT_CONTAINER_ID="$id/blobServices/default/containers/$container"
}

BLOB_CONTRIBUTOR_ROLE="ba92f5b4-2d11-453d-a403-e96b0029c9fe"   # Storage Blob Data Contributor (built-in role id)
grant_output() {  # grant_output <object id> <principal type> <role id> <who may do what>: on your container only
    mutate role assignment create --assignee-object-id "$1" --assignee-principal-type "$2" --role "$3" \
        --scope "$OUTPUT_CONTAINER_ID" --output none \
        || die "could not let $4 the container $EXISTING_ACCOUNT/$OUTPUT_CONTAINER: you need Owner or User Access Administrator on that storage account"
    log_done "access given on the container $EXISTING_ACCOUNT/$OUTPUT_CONTAINER: $4" "let $4 the container $EXISTING_ACCOUNT/$OUTPUT_CONTAINER"
}

ensure_resource_group() {
    if [ "$(query group exists --name "$RESOURCE_GROUP" --output tsv)" = "true" ]; then
        log_info "resource group $RESOURCE_GROUP exists"
        [ -n "$LOCATION" ] || LOCATION="$(query group show --name "$RESOURCE_GROUP" --query location --output tsv)"
        return 0
    fi
    [ -n "$LOCATION" ] || usage_error "the resource group $RESOURCE_GROUP does not exist: pass --location <region> to create it"
    mutate group create --name "$RESOURCE_GROUP" --location "$LOCATION" --output none
    log_done "resource group $RESOURCE_GROUP created in $LOCATION" "create the resource group $RESOURCE_GROUP in $LOCATION"
}

deploy_code() {
    local app; app="$(stack_output functionAppName)"
    if [ -z "$app" ]; then $DRY_RUN && { log_done "" "upload the function package"; return 0; }; die "the stack has no function app"; fi
    log_step "uploading the function package to $app"
    mutate functionapp deployment source config-zip --resource-group "$RESOURCE_GROUP" --name "$app" \
        --src "$(az_path "$ZIP_PATH")" --build-remote false --output none \
        || die "the function package upload failed: see the function app $app in the Azure portal"
    log_done "function package ${ZIP_SHA:0:12}... deployed to $app" ""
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

store_key() {  # store_key <provider> <key>: through a private temporary file, never on a command line
    local provider="$1" key="$2" output vault name tmp try=1
    [ -n "$key" ] || die "refusing to store an empty $provider admin key"
    if [ "$provider" = "anthropic" ]; then output="anthropicSecretName"; else output="openAISecretName"; fi
    vault="$(stack_output keyVaultName)"; name="$(stack_output "$output")"
    if [ -z "$vault" ] || [ -z "$name" ]; then
        $DRY_RUN && { log_done "" "store the $provider admin key in the stack's Key Vault"; return 0; }
        die "the stack has no Key Vault secret for $provider (is $provider turned on? see --providers)"
    fi
    if $DRY_RUN; then log_done "" "store the $provider admin key as secret $name in Key Vault $vault"; return 0; fi
    tmp="$(private_file ai-exporter-key)"
    printf '%s' "$key" > "$tmp"
    # A new role assignment (Key Vault Secrets Officer) can take a few minutes to reach Key Vault: retry until then.
    until az_sub keyvault secret set --vault-name "$vault" --name "$name" --file "$(az_path "$tmp")" \
            --encoding utf-8 --content-type "text/plain" --output none 2> "$WORKDIR/key-error"; do
        # Retried: the new role or the new vault not reachable yet (403, DNS, timeouts, 5xx); anything else stops.
        if [ "$try" -ge "$KEY_RETRIES" ] || ! grep -qiE "forbidden|not authorized|403|resolve|getaddrinfo|name or service not known|timed out|timeout|connection|50[0-4]" "$WORKDIR/key-error"; then
            rm -f "$tmp"; sed 's/^/  /' "$WORKDIR/key-error" >&2
            die "could not store the $provider admin key in Key Vault $vault"
        fi
        log_info "waiting for the Key Vault permission to take effect ($try/$KEY_RETRIES)..."
        sleep "$KEY_RETRY_SECONDS"; try=$((try + 1))
    done
    rm -f "$tmp"
    log_info "$provider admin key stored in Key Vault $vault"
}

# -- state -----------------------------------------------------------------------------------------------------------
save_state() {  # ids and names only, never a key
    $DRY_RUN && return 0
    (umask 077; printf '%s\n' "STACK=$STACK" "RESOURCE_GROUP=$RESOURCE_GROUP" "LOCATION=$LOCATION" \
        "SUBSCRIPTION=$SUBSCRIPTION" "RELEASE=$RELEASE" "PROVIDERS=$PROVIDERS" \
        "OUTPUT_CONTAINER_ID=$OUTPUT_CONTAINER_ID" > "$STATE_FILE")
}
state_get() { sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1; }
param_get() { sed -n "s/^  \"$1\": {\"value\": \"\{0,1\}\([^\"]*\)\"\{0,1\}}.*/\1/p" "$PARAMS_STATE" | head -n 1; }
load_state() {
    [ -f "$STATE_FILE" ] || die "no install found for stack $STACK ($STATE_FILE is missing): run ./setup-ai-exporter-azure.sh install first, or pass --stack <name>"
    local saved_sub; saved_sub="$(state_get SUBSCRIPTION)"
    if [ -n "$SUBSCRIPTION" ] && [ "$SUBSCRIPTION" != "$saved_sub" ]; then
        die "the stack $STACK is installed in subscription $saved_sub, not $SUBSCRIPTION"
    fi
    STACK="$(state_get STACK)"; RESOURCE_GROUP="$(state_get RESOURCE_GROUP)"; LOCATION="$(state_get LOCATION)"
    SUBSCRIPTION="$saved_sub"; RELEASE="$(state_get RELEASE)"; PROVIDERS="$(state_get PROVIDERS)"
    OUTPUT_CONTAINER_ID="$(state_get OUTPUT_CONTAINER_ID)"
}
load_params() {  # the install's own settings, so an upgrade or uninstall redeploys exactly them
    [ -f "$PARAMS_STATE" ] || die "the settings of stack $STACK are missing ($PARAMS_STATE): run install again with the same options"
    BACKFILL="$(param_get backfillMonths)"; REQUESTER_MODE="$(param_get requesterMode)"; SCHEDULE="$(param_get schedule)"
    OUTPUT_ACCOUNT="$(param_get outputAccountName)"; OUTPUT_CONTAINER="$(param_get outputContainer)"
    OUTPUT_PREFIX="$(param_get outputPrefix)"; CLOUDPI_PRINCIPAL="$(param_get cloudPiPrincipalId)"
    ALARM_EMAIL="$(param_get alarmEmail)"; OLD_ORG_ID="$(param_get orgId)"
    EXISTING_ACCOUNT="$(param_get existingOutputAccount)"; EXISTING_URL="$(param_get existingOutputUrl)"
}

# -- gateway sources (spec 147 Task 26a) -----------------------------------------------------------------------------
# The same commands as setup-ai-exporter.sh on AWS. A source is the container LiteLLM's azure_storage logger writes
# to, in any storage account; the function reads it with its managed identity, which this script gives Storage Blob
# Data Reader on that container only. The settings are kept in the stack's gateway state file (written by this script
# only, so no JSON parser is needed): GW_SOURCE_<name>=<its JSON>, GW_ACCOUNT_ / GW_BUCKET_ (container) / GW_PREFIX_ /
# GW_CONTAINER_<name> (the container's resource id, for the role), GW_SCOPE_<name>_<provider> for the overlap check,
# and GW_MAP=<one account-map entry> lines. The template's gatewaySources / gatewayAccountMap are made from them.
GW_STATE="" GW_NEXT=""
GW_LOGS="" GW_NAME="" GW_TYPE="" GW_ACCOUNT="" GW_CONTAINER="" GW_PREFIX="" GW_NO_PERSON="" GW_LOG_SUB=""
ANT_WS="" ANT_KEYS="" ANT_ALL=false OAI_PROJ="" OAI_KEYS="" OAI_ALL=false
MAP_SOURCE="" MAP_PROVIDER="" MAP_ACCOUNT="" MAP_MODEL="" MAP_API="" MAP_KEY_ALIAS=""
GW_CONNECTIONS="" GW_AGENT_KEY="" GW_SLICE_KEYS=""
GW_ID_LIST='^[A-Za-z0-9_.:-]+(,[A-Za-z0-9_.:-]+)*$'
BLOB_READER_ROLE="2a2b9908-6ea1-4ae2-8e65-a410df84e7d1"   # Storage Blob Data Reader (built-in role id)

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
    grep -v -e "^GW_SOURCE_$2=" -e "^GW_ACCOUNT_$2=" -e "^GW_BUCKET_$2=" -e "^GW_PREFIX_$2=" -e "^GW_CONTAINER_$2=" \
        -e "^GW_SCOPE_$2_" -e "$map_rule" "$1" > "$tmp" || true
    cat "$tmp" > "$1"; rm -f "$tmp"
}
gw_container_used() {  # gw_container_used <state file> <container id>: some source still reads that container
    sed -n 's/^GW_CONTAINER_[a-z0-9-]*=//p' "$1" 2>/dev/null | grep -qxF -- "$2"
}

gw_param() {  # gw_param sources|map: the template parameter's JSON array, from $GW_NEXT (a change) or the saved state
    local file="${GW_NEXT:-$GW_STATE}" out="" name
    if [ "$1" = sources ]; then
        for name in $(gw_names "$file"); do out+="${out:+,}$(gw_get "$file" "GW_SOURCE_$name")"; done
    elif [ -f "$file" ]; then
        out="$(sed -n 's/^GW_MAP=//p' "$file" | paste -sd, -)"
    fi
    printf '[%s]' "$out"
}
template_has_gateway() { grep -q '"gatewaySources"' "$TEMPLATE_PATH"; }

gw_container_id() {  # gw_container_id <account> <container>: the container's resource id (the account must exist)
    local id
    id="$(az storage account show --name "$1" --subscription "$GW_LOG_SUB" --query id --output tsv 2>/dev/null)" || id=""
    [[ "$id" =~ ^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$ ]] \
        || die "the storage account $1 was not found in subscription $GW_LOG_SUB (pass --log-subscription <id> when it is in another subscription)"
    local group="${id#*/resourceGroups/}"
    az storage container-rm show --storage-account "$1" --resource-group "${group%%/*}" --name "$2" --subscription "$GW_LOG_SUB" --output none > /dev/null 2>&1 \
        || die "the storage account $1 has no container $2 (or you may not see it)"
    echo "$id/blobServices/default/containers/$2"
}

gw_principal() {  # the function's managed identity (object id), from the stack
    local principal; principal="$(stack_output identityPrincipalId)"
    [ -n "$principal" ] || die "the stack $STACK has no function identity output: upgrade it to a release with gateway sources first"
    echo "$principal"
}

gw_grant() {  # gw_grant <container id>: the function may read that container (only)
    local principal; principal="$(gw_principal)" || exit 1
    mutate role assignment create --assignee-object-id "$principal" --assignee-principal-type ServicePrincipal \
        --role "$BLOB_READER_ROLE" --scope "$1" --output none \
        || die "could not let the function read the container $1: you need Owner or User Access Administrator on its storage account"
    log_done "the function may read ${1##*/storageAccounts/} (Storage Blob Data Reader)" "let the function read ${1##*/storageAccounts/} (Storage Blob Data Reader)"
}

gw_undo_grant() {  # the settings were not changed: remove the read access just given (no saved state records it)
    log_warn "the settings were not changed: removing the read access just given to ${GW_UNDO##*/storageAccounts/}"
    gw_revoke "$GW_UNDO" "$(gw_principal)"
}

gw_revoke() {  # gw_revoke <container id> <principal>: remove that read access again
    mutate role assignment delete --assignee "$2" --role "$BLOB_READER_ROLE" --scope "$1" --output none \
        || log_warn "could not remove the function's read access to ${1##*/storageAccounts/}: remove the role assignment in the portal"
}

gw_prepare() {  # gateway commands: the install, its settings and its release template, which must know gateways
    load_params
    need_tool curl
    WORKDIR="$(mktemp -d)"
    check_az
    # the install's own deployer keeps its access (a stack redeploy sets the deployer's role assignments)
    DEPLOYER_ID="$(param_get deployerObjectId)"; DEPLOYER_TYPE="$(param_get deployerPrincipalType)"
    fetch_release "$RELEASE"
    template_has_gateway || die "the installed release $RELEASE has no gateway support: upgrade it first (./setup-ai-exporter-azure.sh upgrade <a release with gateway sources> --stack $STACK)"
}

gw_commit() {  # gw_commit <new state file> <what was done> <what a dry run would do>: redeploy the settings, save them
    GW_NEXT="$1"
    deploy_stack
    if $DRY_RUN; then log_done "" "$3"; return 0; fi
    (umask 077; cat "$1" > "$GW_STATE")
    log_done "$2" "$3"
}

gw_finish() {
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "the next run reads the gateway logs; see ./setup-ai-exporter-azure.sh status --stack $STACK afterwards (the run log's gateway section)"
}

gw_only_name() {  # the name of the only source; empty when there are none or several
    local names; names="$(gw_names "$GW_STATE")"
    [ "$(grep -c . <<< "$names")" -ne 1 ] || echo "$names"
}

cmd_gateway_source() {  # add-gateway-source / set-gateway-source
    local mode="$1"
    load_state
    if [ -n "$GW_LOGS" ]; then   # --logs is --storage-account, --container and --prefix in one
        [ -z "$GW_ACCOUNT$GW_CONTAINER$GW_PREFIX" ] || usage_error "give --logs, or --storage-account, --container and --prefix, not both"
        blob_location --logs "$GW_LOGS"
        GW_ACCOUNT="$BLOB_ACCOUNT"; GW_CONTAINER="$BLOB_CONTAINER"; GW_PREFIX="$BLOB_FOLDER"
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
        [ -n "$GW_PREFIX" ] || usage_error "the export's folder is required for --type langfuse (--logs https://<account>.blob.core.windows.net/<container>/<export prefix>/<Langfuse project id>, or --prefix)"
        lf_json="$(gw_langfuse_json)" || exit $?
    else
        [ -z "$GW_CONNECTIONS$GW_AGENT_KEY$GW_SLICE_KEYS" ] || usage_error "--connection, --agent-key and --slice-keys are for --type langfuse only"
    fi
    [ -n "$GW_ACCOUNT" ] || usage_error "--logs https://<account>.blob.core.windows.net/<container>[/<folder>] is required: where the gateway writes its logs"
    check_value --storage-account "$GW_ACCOUNT" '^[a-z0-9]{3,24}$' "a storage account name (3-24 lowercase letters and digits)"
    [ -n "$GW_CONTAINER" ] || usage_error "--container <the container the gateway logs to: LiteLLM's AZURE_STORAGE_FILE_SYSTEM> is required"
    check_value --container "$GW_CONTAINER" '^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])$' "a container name (lowercase letters, digits, '-')"
    [ -z "$GW_PREFIX" ] || check_value --prefix "$GW_PREFIX" '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' "a folder like gateway-logs (no leading or trailing /)"
    [ -z "$GW_LOG_SUB" ] || check_value --log-subscription "$GW_LOG_SUB" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' "a subscription id (a GUID)"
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
    GW_LOG_SUB="${GW_LOG_SUB:-$SUBSCRIPTION}"
    local container_id old_container new name other p
    container_id="$(gw_container_id "$GW_ACCOUNT" "$GW_CONTAINER")" || exit 1
    # Are there any logs? Only asked of those who may list them (most may not: it needs a data role of their own).
    local seen
    if seen="$(az storage blob list --account-name "$GW_ACCOUNT" --container-name "$GW_CONTAINER" --prefix "${GW_PREFIX:+$GW_PREFIX/}" \
            --num-results 1 --auth-mode login --subscription "$GW_LOG_SUB" --query "length(@)" --output tsv 2>/dev/null)" && [ "$seen" = 0 ]; then
        log_warn "no log files seen in $GW_ACCOUNT/$GW_CONTAINER/${GW_PREFIX:+$GW_PREFIX/}: check the container and folder"
    fi
    old_container="$(gw_get "$GW_STATE" "GW_CONTAINER_$GW_NAME")"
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
    json="{\"name\":\"$GW_NAME\",\"type\":\"$GW_TYPE\",\"storage\":\"blob\",\"account\":\"$GW_ACCOUNT\",\"bucket\":\"$GW_CONTAINER\",\"prefix\":\"$GW_PREFIX\",\"scope\":{$scope}"
    [ -z "$GW_NO_PERSON" ] || json+=",\"no_person_ids\":$(json_list "$GW_NO_PERSON")"
    [ -z "$lf_json" ] || json+=",\"langfuse\":$lf_json"
    json+="}"
    { echo "GW_SOURCE_$GW_NAME=$json"; echo "GW_ACCOUNT_$GW_NAME=$GW_ACCOUNT"; echo "GW_BUCKET_$GW_NAME=$GW_CONTAINER"
      echo "GW_PREFIX_$GW_NAME=$GW_PREFIX"; echo "GW_CONTAINER_$GW_NAME=$container_id"
      [ -z "$ant" ] || echo "GW_SCOPE_${GW_NAME}_anthropic=$ant"
      [ -z "$oai" ] || echo "GW_SCOPE_${GW_NAME}_openai=$oai"; } >> "$new"
    gw_grant "$container_id"             # first, so the first run with the new settings may already read
    if ! gw_container_used "$GW_STATE" "$container_id" 2>/dev/null; then GW_UNDO="$container_id"; ON_FAIL=gw_undo_grant; fi
    local done_word="added"; [ "$mode" = add ] || done_word="changed"
    gw_commit "$new" "gateway source $GW_NAME $done_word" "$mode the gateway source $GW_NAME"
    ON_FAIL=""
    if [ -n "$old_container" ] && [ "$old_container" != "$container_id" ] && ! gw_container_used "$new" "$old_container"; then
        gw_revoke "$old_container" "$(gw_principal)"
    fi
    gw_finish
}

cmd_remove_gateway_source() {
    load_state
    GW_NAME="${GW_NAME:-$(gw_only_name)}"
    [ -n "$GW_NAME" ] || usage_error "--name <name> is required"
    [ -n "$(gw_get "$GW_STATE" "GW_SOURCE_$GW_NAME")" ] || die "there is no gateway source $GW_NAME (see list-gateway-sources)"
    gw_prepare
    local new container; container="$(gw_get "$GW_STATE" "GW_CONTAINER_$GW_NAME")"
    new="$(private_file ai-exporter-state)"; cat "$GW_STATE" > "$new"
    gw_drop "$new" "$GW_NAME"
    gw_commit "$new" "gateway source $GW_NAME removed (its logs are no longer read)" "remove the gateway source $GW_NAME"
    if [ -n "$container" ] && ! gw_container_used "$new" "$container"; then gw_revoke "$container" "$(gw_principal)"; fi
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
        echo "$name: $(gw_get "$GW_STATE" "GW_SOURCE_$name" | sed -n 's/.*"type":"\([^"]*\)".*/\1/p') logs at abfss://$(gw_get "$GW_STATE" "GW_BUCKET_$name")@$(gw_get "$GW_STATE" "GW_ACCOUNT_$name").dfs.core.windows.net/${prefix:+$prefix/}"
        echo "    $(gw_get "$GW_STATE" "GW_SOURCE_$name")"
    done
    $any || { echo "no gateway sources (add one with add-gateway-source)"; return 0; }
    sed -n 's/^GW_MAP=/    account map: /p' "$GW_STATE"
}

gw_revoke_all() {  # uninstall: remove every log container read access while the function's identity still exists
    [ -f "$GW_STATE" ] || return 0
    local principal container
    principal="$(stack_output identityPrincipalId)"
    [ -n "$principal" ] || return 0
    for container in $(sed -n 's/^GW_CONTAINER_[a-z0-9-]*=//p' "$GW_STATE" | sort -u); do
        gw_revoke "$container" "$principal"
    done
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
    [[ ",$PROVIDERS," != *",aws-bedrock,"* ]] || usage_error "aws-bedrock is split by the AWS edition only (setup-ai-exporter.sh): its bill is in the AWS CUR"
    [[ "$PROVIDERS" =~ ^(anthropic|openai)(,(anthropic|openai))?$ ]] || usage_error "--providers must be anthropic, openai or anthropic,openai (got '$PROVIDERS')"
    check_value --backfill-months "$BACKFILL" '^([0-9]|[1-9][0-9]|1[01][0-9]|120)$' "a whole number from 0 to 120"
    check_value --requester-mode "$REQUESTER_MODE" '^(full|hashed)$' "full or hashed"
    check_value --schedule "$SCHEDULE" '^[0-9*/,-]+( [0-9A-Za-z*/,?-]+){5}$' "an NCRONTAB expression with six fields, for example \"0 0 6 * * *\""
    [ -z "$LOCATION" ] || check_value --location "$LOCATION" '^[a-z0-9]+$' "an Azure region name, for example eastus"
    [ -z "$OUTPUT_ACCOUNT" ] || check_value --output-account "$OUTPUT_ACCOUNT" '^[a-z0-9]{3,24}$' "3-24 lowercase letters and digits"
    [ -z "$OUTPUT_CONTAINER" ] || check_value --output-container "$OUTPUT_CONTAINER" '^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])$' "a container name (lowercase letters, digits, '-')"
    check_value --output-prefix "$OUTPUT_PREFIX" '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$' "a folder name"
    [ -z "$CLOUDPI_PRINCIPAL" ] || check_value --cloudpi-principal-id "$CLOUDPI_PRINCIPAL" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' "an Entra ID object id (a GUID)"
    [ -z "$ALARM_EMAIL" ] || check_value --alarm-email "$ALARM_EMAIL" '^[^@[:space:]"]+@[^@[:space:]"]+\.[^@[:space:]"]+$' "an e-mail address"
    if [ -f "$STATE_FILE" ]; then
        local saved_rg; saved_rg="$(state_get RESOURCE_GROUP)"
        [ "$saved_rg" = "$RESOURCE_GROUP" ] || die "the stack $STACK is already installed in resource group $saved_rg: use --stack <another name> for a second install"
    fi
    need_tool curl
    WORKDIR="$(mktemp -d)"
    check_az
    choose_storage
    # Ask for the keys now, so a missing key stops the install before anything is created.
    if provider_on anthropic; then ANTHROPIC_KEY="$(read_key anthropic)"; fi
    if provider_on openai; then OPENAI_KEY="$(read_key openai)"; fi
    fetch_release "$RELEASE"
    require_existing_account_support
    ensure_resource_group
    # Your own read access comes first: if you may not give roles on the container, nothing has been deployed yet.
    [ -z "$EXISTING_ACCOUNT" ] || grant_output "$DEPLOYER_ID" "$DEPLOYER_TYPE" "$BLOB_READER_ROLE" "you read"
    deploy_stack
    if [ -n "$EXISTING_ACCOUNT" ]; then
        local function_id; function_id="$(stack_output identityPrincipalId)"
        if [ -z "$function_id" ]; then
            $DRY_RUN || die "the stack $STACK has no function identity"
            log_done "" "let the function write the container $EXISTING_ACCOUNT/$OUTPUT_CONTAINER"
        else
            grant_output "$function_id" ServicePrincipal "$BLOB_CONTRIBUTOR_ROLE" "the function write"
        fi
        [ -z "$CLOUDPI_PRINCIPAL" ] || grant_output "$CLOUDPI_PRINCIPAL" ServicePrincipal "$BLOB_READER_ROLE" "CloudPi read"
    fi
    [ -z "$ANTHROPIC_KEY" ] || store_key anthropic "$ANTHROPIC_KEY"
    [ -z "$OPENAI_KEY" ] || store_key openai "$OPENAI_KEY"
    ANTHROPIC_KEY="" OPENAI_KEY=""
    deploy_code
    save_state
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    local account; account="$(stack_output outputAccountName)"
    log_info "installed. Files go to $account/$OUTPUT_CONTAINER/$OUTPUT_PREFIX/ every day at the scheduled time."
    log_info "for CloudPi's onboarding screen: storage account $account, container $OUTPUT_CONTAINER, folder $OUTPUT_PREFIX"
    warn_new_folder "$before"
    log_info "start a run now with: ./setup-ai-exporter-azure.sh run-now --stack $STACK"
}

cmd_upgrade() {
    [ -n "$POSITIONAL" ] || usage_error "upgrade needs the release tag: ./setup-ai-exporter-azure.sh upgrade <tag>"
    load_state; load_params
    local before="$RELEASE"
    need_tool curl
    WORKDIR="$(mktemp -d)"
    check_az
    # The deployer saved at install keeps its roles: whoever runs the upgrade must not replace it, or the original
    # installer loses its Key Vault role and their next set-key fails with 403 (review, 2026-12-04). As the gateway
    # commands and uninstall do.
    local saved_id saved_type
    saved_id="$(param_get deployerObjectId)"; saved_type="$(param_get deployerPrincipalType)"
    if [ -n "$saved_id" ]; then
        [ "$saved_id" = "$DEPLOYER_ID" ] || log_info "keeping the install's deployer ($saved_type $saved_id) and its roles"
        DEPLOYER_ID="$saved_id"; DEPLOYER_TYPE="${saved_type:-$DEPLOYER_TYPE}"
    fi
    fetch_release "$POSITIONAL"
    # The release's template with this install's own settings (a newer template may add resources), then the code.
    deploy_stack
    deploy_code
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
    # Read into a variable first: a failed read must stop here, not pass an empty key on to store_key.
    local key
    key="$(read_key "$provider")"
    WORKDIR="$(mktemp -d)"
    need_tool az
    store_key "$provider" "$key"
}

cmd_run_now() {
    load_state
    need_tool az
    WORKDIR="$(mktemp -d)"
    local host queue
    host="$(stack_output hostAccountName)"; queue="$(stack_output queueName)"
    [ -n "$host" ] || die "the stack $STACK was not found in resource group $RESOURCE_GROUP"
    # The message is the run's event, the same as on AWS; the function's queue trigger runs it.
    mutate storage message put --account-name "$host" --queue-name "${queue:-ai-exporter-runs}" --auth-mode login \
        --content '{"mode": "plan"}' --output none || die "could not start a run (the queue of $host refused the message)"
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "run started; see ./setup-ai-exporter-azure.sh status --stack $STACK in a few minutes"
}

cmd_status() {
    load_state
    need_tool az
    WORKDIR="$(mktemp -d)"
    local status account container prefix latest
    status="$(query stack group show --name "$STACK" --resource-group "$RESOURCE_GROUP" --query provisioningState --output tsv 2>/dev/null || true)"
    echo "stack:    $STACK (${status:-not found}) in resource group $RESOURCE_GROUP"
    echo "release:  $RELEASE"
    echo "function: $(stack_output functionAppName)"
    account="$(stack_output outputAccountName)"; container="$(stack_output outputContainer)"; prefix="$(stack_output outputPrefix)"
    [ -n "$account" ] || return 0
    echo "files:    abfss://$container@$account.dfs.core.windows.net/$prefix/"
    latest="$(query storage blob list --account-name "$account" --container-name "$container" --prefix "$prefix/_runs/" \
        --auth-mode login --query "sort_by([?ends_with(name, '.json')], &properties.lastModified)[-1].name" --output tsv 2>/dev/null || true)"
    if [ -z "$latest" ] || [ "$latest" = "None" ]; then echo "last run: none yet"; return 0; fi
    # A run writes one log per provider-month: show them all, so a failure is never hidden behind a newer success.
    # Only .json names: the output account is Data Lake Gen2, whose listing also has an entry for each folder.
    local run_dir="${latest%/*}/" names name
    echo "last run: ${run_dir%/}"
    names="$(query storage blob list --account-name "$account" --container-name "$container" --prefix "$run_dir" \
        --auth-mode login --query "[?ends_with(name, '.json')].name" --output tsv 2>/dev/null | tr -d '\r' || true)"
    for name in $names; do
        echo "--- ${name##*/}"
        if query storage blob download --account-name "$account" --container-name "$container" --name "$name" \
            --auth-mode login --file "$(az_path "$WORKDIR/log.json")" --overwrite --output none 2>/dev/null; then
            cat "$WORKDIR/log.json"; echo
        fi
    done
}

cmd_uninstall() {
    load_state; load_params
    need_tool az
    WORKDIR="$(mktemp -d)"
    local account vault answer what manifest="$WORK_ROOT/$RELEASE/ai-exporter-manifest.json" template=""
    account="$(stack_output outputAccountName)"; vault="$(stack_output keyVaultName)"
    what="the exporter stack $STACK in resource group $RESOURCE_GROUP"
    if $DELETE_DATA && [ -n "$EXISTING_ACCOUNT" ]; then
        die "the storage account $EXISTING_ACCOUNT is your own, so this script will not delete it: nothing was deleted. Uninstall without --delete-data, then delete the folder $OUTPUT_PREFIX/ in the container $OUTPUT_CONTAINER yourself if you no longer need it"
    fi
    $DELETE_DATA && what="$what AND the storage account ${account:-<output>} with every FOCUS file (this cannot be undone)"
    if ! $ASSUME_YES; then
        [ -t 0 ] || die "uninstall deletes $what: confirm by running it in a terminal, or add --yes"
        read -r -p "Delete $what? Type yes: " answer
        [ "$answer" = "yes" ] || die "not deleted"
    fi
    gw_revoke_all   # while the function's identity still exists
    if [ -n "$EXISTING_ACCOUNT" ]; then
        # Your storage account is not part of the stack, so the whole stack can go. Checked once more all the same.
        local managed; managed="$(stack_storage)" || die "could not check which storage the stack $STACK manages, so it was not deleted: try again"
        [ -z "$managed" ] || die "the stack $STACK manages a storage account it should not: not deleted. Delete the stack in the Azure portal, keeping that account"
        local function_id; function_id="$(stack_output identityPrincipalId)"
        if [ -n "$function_id" ] && [ -n "$OUTPUT_CONTAINER_ID" ]; then
            mutate role assignment delete --assignee "$function_id" --role "$BLOB_CONTRIBUTOR_ROLE" --scope "$OUTPUT_CONTAINER_ID" --output none \
                || log_warn "could not remove the function's access to $EXISTING_ACCOUNT/$OUTPUT_CONTAINER: remove the role assignment in the portal"
        fi
        log_step "deleting stack $STACK (your storage account $EXISTING_ACCOUNT is not part of it)"
        mutate stack group delete --name "$STACK" --resource-group "$RESOURCE_GROUP" --action-on-unmanage deleteResources --yes --output none \
            || die "the stack could not be deleted: see the deployment stack $STACK in the Azure portal"
        log_info "the storage account $EXISTING_ACCOUNT and its FOCUS files are kept"
    elif $DELETE_DATA; then
        log_step "deleting stack $STACK and everything in it"
        mutate stack group delete --name "$STACK" --resource-group "$RESOURCE_GROUP" --action-on-unmanage deleteAll --yes --output none \
            || die "the stack could not be deleted: see the deployment stack $STACK in the Azure portal"
    else
        # Redeploy with only the output account left in the template: Azure deletes everything else in the right
        # order. Then the stack itself goes, leaving the account and its FOCUS files in place.
        log_step "deleting everything of stack $STACK except the FOCUS files"
        DEPLOYER_ID="$(param_get deployerObjectId)"; DEPLOYER_TYPE="$(param_get deployerPrincipalType)"
        [ ! -f "$manifest" ] || template="$(json_field "$manifest" azure_template_file)"
        TEMPLATE_PATH="$WORK_ROOT/$RELEASE/$template"
        if [ -z "$template" ] || [ ! -f "$TEMPLATE_PATH" ]; then need_tool curl; fetch_release "$RELEASE"; fi
        deploy_stack true
        mutate stack group delete --name "$STACK" --resource-group "$RESOURCE_GROUP" --action-on-unmanage detachAll --yes --output none \
            || die "the stack could not be deleted: see the deployment stack $STACK in the Azure portal"
        [ -z "$account" ] || log_info "the storage account $account and its FOCUS files are kept (delete them with --delete-data)"
    fi
    # Key Vault keeps a deleted vault for 7 days under its name; purge it so the keys are gone and a new install works.
    if [ -n "$vault" ]; then
        mutate keyvault purge --name "$vault" --location "$LOCATION" --output none \
            || log_warn "the deleted Key Vault $vault could not be purged; Azure removes it after 7 days (a reinstall of the same stack needs it gone)"
    fi
    log_info "the resource group $RESOURCE_GROUP is kept; delete it yourself if it is no longer needed"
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
            --location) need_value "$@"; LOCATION="$2"; shift 2 ;;
            --resource-group) need_value "$@"; RESOURCE_GROUP="$2"; shift 2 ;;
            --subscription) need_value "$@"; SUBSCRIPTION="$2"; shift 2 ;;
            --providers) need_value "$@"; PROVIDERS="$2"; shift 2 ;;
            --stack) need_value "$@"; STACK="$2"; shift 2 ;;
            --backfill-months) need_value "$@"; BACKFILL="$2"; shift 2 ;;
            --requester-mode) need_value "$@"; REQUESTER_MODE="$2"; shift 2 ;;
            --schedule) need_value "$@"; SCHEDULE="$2"; shift 2 ;;
            --alarm-email) need_value "$@"; ALARM_EMAIL="$2"; shift 2 ;;
            --output-account) need_value "$@"; OUTPUT_ACCOUNT="$2"; shift 2 ;;
            --output-container) need_value "$@"; OUTPUT_CONTAINER="$2"; shift 2 ;;
            --output-prefix) need_value "$@"; OUTPUT_PREFIX="$2"; PREFIX_GIVEN=1; shift 2 ;;
            --cloudpi-principal-id) need_value "$@"; CLOUDPI_PRINCIPAL="$2"; shift 2 ;;
            --expect-sha256) need_value "$@"; EXPECT_SHA="$2"; shift 2 ;;
            --logs) need_value "$@"; GW_LOGS="$2"; shift 2 ;;
            --name) need_value "$@"; GW_NAME="$2"; shift 2 ;;
            --type) need_value "$@"; GW_TYPE="$2"; shift 2 ;;
            --storage-account) need_value "$@"; GW_ACCOUNT="$2"; shift 2 ;;
            --container) need_value "$@"; GW_CONTAINER="$2"; shift 2 ;;
            --prefix) [ $# -ge 2 ] || usage_error "--prefix needs a value"; GW_PREFIX="$2"; shift 2 ;;
            --log-subscription) need_value "$@"; GW_LOG_SUB="$2"; shift 2 ;;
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
            --expect-template-sha256) need_value "$@"; EXPECT_TEMPLATE_SHA="$2"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --yes) ASSUME_YES=true; shift ;;
            --delete-data) DELETE_DATA=true; shift ;;
            -h|--help) usage; exit 0 ;;
            -*) usage_error "unknown option '$1'" ;;
            *) [ -z "$POSITIONAL" ] || usage_error "unexpected argument '$1'"; POSITIONAL="$1"; shift ;;
        esac
    done
    check_value --stack "$STACK" '^[A-Za-z][A-Za-z0-9-]{0,39}$' "a stack name (letters, digits, '-'; at most 40)"
    RESOURCE_GROUP="${RESOURCE_GROUP:-$STACK}"
    check_value --resource-group "$RESOURCE_GROUP" '^[A-Za-z0-9._()-]{1,90}$' "a resource group name"
    [ -z "$SUBSCRIPTION" ] || check_value --subscription "$SUBSCRIPTION" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' "a subscription id (a GUID)"
    [ -z "$EXPECT_SHA" ] || check_value --expect-sha256 "$EXPECT_SHA" '^[0-9a-f]{64}$' "a SHA-256 (64 lowercase hex characters)"
    [ -z "$EXPECT_TEMPLATE_SHA" ] || check_value --expect-template-sha256 "$EXPECT_TEMPLATE_SHA" '^[0-9a-f]{64}$' "a SHA-256 (64 lowercase hex characters)"
    local base="${AI_EXPORTER_STATE_DIR:-$SCRIPT_DIR}/.cloudpi-ai-exporter-azure.$STACK"
    STATE_FILE="${AI_EXPORTER_STATE:-$base.state}"; PARAMS_STATE="${STATE_FILE%.state}.params.state"
    GW_STATE="${STATE_FILE%.state}.gateway.state"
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
