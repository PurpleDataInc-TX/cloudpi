#!/bin/bash
# =============================================================================
# CloudPi - AI billing exporter setup, Azure edition
# =============================================================================
# Installs the AI billing exporter in YOUR Azure subscription: one Azure Function (Flex Consumption) that collects
# Anthropic (Claude) and OpenAI cost and usage every day, converts it to FOCUS 1.5 and writes it to a new private
# storage account. The same exporter and the same commands as setup-ai-exporter.sh on AWS. See AI-BILLING-EXPORTER.md.
#
#   ./setup-ai-exporter-azure.sh install --release ai-exporter-1.0.0 --org-id 44 --location eastus
#   ./setup-ai-exporter-azure.sh upgrade ai-exporter-1.1.0
#   ./setup-ai-exporter-azure.sh set-key openai        # store a new admin key (key rotation)
#   ./setup-ai-exporter-azure.sh run-now               # start today's run now
#   ./setup-ai-exporter-azure.sh status
#   ./setup-ai-exporter-azure.sh uninstall [--delete-data]
#
# Everything is one Azure deployment stack (--stack) in one resource group: the template from the release
# (ai-exporter-azure-template.json) creates the storage, Key Vault, function app, identity, roles and alert. The release
# files are downloaded into ./ai-exporter/<tag> and checked against the SHA-256s in its manifest before use (pin them
# with --expect-sha256 / --expect-template-sha256 obtained from CloudPi through another channel).
# Admin keys go to Key Vault only through private temporary files: never on a command line, never in a log, never in
# the state file. They are read from a hidden prompt (or ANTHROPIC_ADMIN_KEY / OPENAI_ADMIN_KEY).
# Each stack has its own state files (.cloudpi-ai-exporter-azure.<stack>.state and .params.state: ids and settings).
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
STACK="cloudpi-ai-exporter" RESOURCE_GROUP="" LOCATION="" SUBSCRIPTION="" RELEASE="" ORG_ID=""
PROVIDERS="anthropic,openai" BACKFILL=2 REQUESTER_MODE="full" SCHEDULE="0 0 6 * * *" ALARM_EMAIL=""
OUTPUT_ACCOUNT="" OUTPUT_CONTAINER="ai-focus" OUTPUT_PREFIX="ai-billing" CLOUDPI_PRINCIPAL="" POSITIONAL=""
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
die() { log_error "$1"; exit 1; }
usage_error() { log_error "$1"; echo "Run ./setup-ai-exporter-azure.sh --help for the options." >&2; exit 2; }

# Every az call names the subscription (never the CLI's changing default). Reads change nothing and always run;
# anything that changes Azure goes through `mutate`, which a dry run only prints.
az_sub() { az "$@" --subscription "$SUBSCRIPTION"; }
query() { az_sub "$@"; }
mutate() {
    if $DRY_RUN; then echo "  (dry run) az $* --subscription $SUBSCRIPTION"; return 0; fi
    az_sub "$@"
}

usage() {
    cat <<'EOF'
Usage: ./setup-ai-exporter-azure.sh <command> [options]

Commands
  install            deploy the exporter (storage, Key Vault, function app, daily timer, alert) and store the admin keys
  upgrade <tag>      move the function to another release; settings and keys stay as they are
  set-key <provider> store a new admin key for anthropic or openai (key rotation)
  run-now            start a run now instead of waiting for the daily timer
  status             the stack's status and the newest run logs
  uninstall          delete everything; the storage account with the FOCUS files is kept unless --delete-data

Install options
  --release <tag>              REQUIRED. GitHub Release of cloudpi to install, for example ai-exporter-1.0.0
  --org-id <id>                REQUIRED. Your CloudPi organization id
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
  --output-account <name>      storage account for the FOCUS files (default aifocus<unique>)
  --output-container <name>    container for the FOCUS files (default ai-focus)
  --output-prefix <prefix>     folder in that container (default ai-billing)
  --cloudpi-principal-id <id>  object id of the service principal CloudPi reads the files with (read-only access)
  --expect-sha256 <sha256>     install/upgrade only a function package with this SHA-256 (from CloudPi)
  --expect-template-sha256 <sha256>
                               install/upgrade only a template with this SHA-256 (use both pins together)

General options
  --dry-run                    print what would change, change nothing
  --yes                        do not ask (uninstall)
  --delete-data                uninstall: also delete the storage account and every FOCUS file in it
  -h, --help

Admin keys: the script asks for them with a hidden prompt. Without a terminal, set ANTHROPIC_ADMIN_KEY and/or
OPENAI_ADMIN_KEY in the environment instead. Gateway sources (cost per team / user) are not available on Azure yet.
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
    [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "release '$tag' is not a valid tag (for example ai-exporter-1.0.0)"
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
        printf '  "orgId": {"value": "%s"},\n' "$(json_escape "$ORG_ID")"
        printf '  "enableAnthropic": {"value": %s},\n  "enableOpenAI": {"value": %s},\n' "$ant" "$oai"
        printf '  "backfillMonths": {"value": %s},\n' "$BACKFILL"
        printf '  "requesterMode": {"value": "%s"},\n' "$REQUESTER_MODE"
        printf '  "schedule": {"value": "%s"},\n' "$(json_escape "$SCHEDULE")"
        printf '  "outputAccountName": {"value": "%s"},\n' "$OUTPUT_ACCOUNT"
        printf '  "outputContainer": {"value": "%s"},\n' "$OUTPUT_CONTAINER"
        printf '  "outputPrefix": {"value": "%s"},\n' "$(json_escape "$OUTPUT_PREFIX")"
        printf '  "deployerObjectId": {"value": "%s"},\n' "$DEPLOYER_ID"
        printf '  "deployerPrincipalType": {"value": "%s"},\n' "$DEPLOYER_TYPE"
        printf '  "cloudPiPrincipalId": {"value": "%s"},\n' "$CLOUDPI_PRINCIPAL"
        printf '  "alarmEmail": {"value": "%s"},\n' "$(json_escape "$ALARM_EMAIL")"
        printf '  "uninstalling": {"value": %s}\n }\n}\n' "$uninstalling"
    } > "$file"
}

deploy_stack() {  # deploy_stack [uninstalling]: create or update the deployment stack from the release template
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
        "SUBSCRIPTION=$SUBSCRIPTION" "RELEASE=$RELEASE" "ORG_ID=$ORG_ID" "PROVIDERS=$PROVIDERS" > "$STATE_FILE")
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
    SUBSCRIPTION="$saved_sub"; RELEASE="$(state_get RELEASE)"; ORG_ID="$(state_get ORG_ID)"; PROVIDERS="$(state_get PROVIDERS)"
}
load_params() {  # the install's own settings, so an upgrade or uninstall redeploys exactly them
    [ -f "$PARAMS_STATE" ] || die "the settings of stack $STACK are missing ($PARAMS_STATE): run install again with the same options"
    BACKFILL="$(param_get backfillMonths)"; REQUESTER_MODE="$(param_get requesterMode)"; SCHEDULE="$(param_get schedule)"
    OUTPUT_ACCOUNT="$(param_get outputAccountName)"; OUTPUT_CONTAINER="$(param_get outputContainer)"
    OUTPUT_PREFIX="$(param_get outputPrefix)"; CLOUDPI_PRINCIPAL="$(param_get cloudPiPrincipalId)"
    ALARM_EMAIL="$(param_get alarmEmail)"
}

# -- commands --------------------------------------------------------------------------------------------------------
cmd_install() {
    [ -n "$RELEASE" ] || usage_error "--release <tag> is required"
    [ -n "$ORG_ID" ] || usage_error "--org-id <id> is required"
    check_value --org-id "$ORG_ID" '^[A-Za-z0-9_-]+$' "letters, digits, '_' or '-'"
    [[ "$PROVIDERS" =~ ^(anthropic|openai)(,(anthropic|openai))?$ ]] || usage_error "--providers must be anthropic, openai or anthropic,openai (got '$PROVIDERS')"
    check_value --backfill-months "$BACKFILL" '^([0-9]|[1-9][0-9]|1[01][0-9]|120)$' "a whole number from 0 to 120"
    check_value --requester-mode "$REQUESTER_MODE" '^(full|hashed)$' "full or hashed"
    check_value --schedule "$SCHEDULE" '^[0-9*/,-]+( [0-9A-Za-z*/,?-]+){5}$' "an NCRONTAB expression with six fields, for example \"0 0 6 * * *\""
    [ -z "$LOCATION" ] || check_value --location "$LOCATION" '^[a-z0-9]+$' "an Azure region name, for example eastus"
    [ -z "$OUTPUT_ACCOUNT" ] || check_value --output-account "$OUTPUT_ACCOUNT" '^[a-z0-9]{3,24}$' "3-24 lowercase letters and digits"
    check_value --output-container "$OUTPUT_CONTAINER" '^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])$' "a container name (lowercase letters, digits, '-')"
    check_value --output-prefix "$OUTPUT_PREFIX" '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$' "a folder name"
    [ -z "$CLOUDPI_PRINCIPAL" ] || check_value --cloudpi-principal-id "$CLOUDPI_PRINCIPAL" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' "an Entra ID object id (a GUID)"
    [ -z "$ALARM_EMAIL" ] || check_value --alarm-email "$ALARM_EMAIL" '^[^@[:space:]"]+@[^@[:space:]"]+\.[^@[:space:]"]+$' "an e-mail address"
    if [ -f "$STATE_FILE" ]; then
        local saved_rg; saved_rg="$(state_get RESOURCE_GROUP)"
        [ "$saved_rg" = "$RESOURCE_GROUP" ] || die "the stack $STACK is already installed in resource group $saved_rg: use --stack <another name> for a second install"
    fi
    need_tool curl
    # Ask for the keys first, so a missing key stops the install before anything is created.
    if provider_on anthropic; then ANTHROPIC_KEY="$(read_key anthropic)"; fi
    if provider_on openai; then OPENAI_KEY="$(read_key openai)"; fi
    WORKDIR="$(mktemp -d)"
    check_az
    fetch_release "$RELEASE"
    ensure_resource_group
    deploy_stack
    [ -z "$ANTHROPIC_KEY" ] || store_key anthropic "$ANTHROPIC_KEY"
    [ -z "$OPENAI_KEY" ] || store_key openai "$OPENAI_KEY"
    ANTHROPIC_KEY="" OPENAI_KEY=""
    deploy_code
    save_state
    if $DRY_RUN; then log_dry_run_end; return 0; fi
    log_info "installed. Files go to $(stack_output outputAccountName)/$OUTPUT_CONTAINER/$OUTPUT_PREFIX/ every day at the scheduled time."
    log_info "start a run now with: ./setup-ai-exporter-azure.sh run-now --stack $STACK"
}

cmd_upgrade() {
    [ -n "$POSITIONAL" ] || usage_error "upgrade needs the release tag: ./setup-ai-exporter-azure.sh upgrade <tag>"
    load_state; load_params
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
        --auth-mode login --query "[?ends_with(name, '.json')].name" --output tsv 2>/dev/null || true)"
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
    $DELETE_DATA && what="$what AND the storage account ${account:-<output>} with every FOCUS file (this cannot be undone)"
    if ! $ASSUME_YES; then
        [ -t 0 ] || die "uninstall deletes $what: confirm by running it in a terminal, or add --yes"
        read -r -p "Delete $what? Type yes: " answer
        [ "$answer" = "yes" ] || die "not deleted"
    fi
    if $DELETE_DATA; then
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
    $DRY_RUN || rm -f "$STATE_FILE" "$PARAMS_STATE"
}

main() {
    local cmd="${1:-}"
    [ $# -eq 0 ] || shift
    case "$cmd" in
        -h|--help|help) usage; exit 0 ;;
        install|upgrade|set-key|run-now|status|uninstall) ;;
        add-gateway-source|set-gateway-source|remove-gateway-source|add-account-map|list-gateway-sources)
            die "gateway sources are not available on Azure yet: they come in a later release (spec 147 Task 26a)" ;;
        "") usage; exit 2 ;;
        *) usage_error "unknown command '$cmd'" ;;
    esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --release) need_value "$@"; RELEASE="$2"; shift 2 ;;
            --org-id) need_value "$@"; ORG_ID="$2"; shift 2 ;;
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
            --output-prefix) need_value "$@"; OUTPUT_PREFIX="$2"; shift 2 ;;
            --cloudpi-principal-id) need_value "$@"; CLOUDPI_PRINCIPAL="$2"; shift 2 ;;
            --expect-sha256) need_value "$@"; EXPECT_SHA="$2"; shift 2 ;;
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
    case "$cmd" in
        install) cmd_install ;;
        upgrade) cmd_upgrade ;;
        set-key) cmd_set_key ;;
        run-now) cmd_run_now ;;
        status) cmd_status ;;
        uninstall) cmd_uninstall ;;
    esac
}

main "$@"
