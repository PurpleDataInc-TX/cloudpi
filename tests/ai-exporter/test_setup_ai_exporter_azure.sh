#!/usr/bin/env bash
# =============================================================================
# Tests for setup-ai-exporter-azure.sh. They run the real script against a fake `az` and `curl` (tests/ai-exporter/
# fakebin), so nothing real is downloaded or changed. Run:  bash tests/ai-exporter/test_setup_ai_exporter_azure.sh
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../setup-ai-exporter-azure.sh"
ANT_KEY="sk-ant-admin01-test-only-not-a-real-key"
OAI_KEY="sk-admin-test-only-not-a-real-key"
SUB="11111111-2222-3333-4444-555555555555"
CONTAINER="https://acmebilling.blob.core.windows.net/billing"   # the customer's own, existing container
PASS=0 FAIL=0 FAILED=()

sha() { sha256sum "$1" | cut -d' ' -f1; }

make_release() {  # make_release <tag> <version> [package content] [azure: yes|no] [gateway parameters: yes|no]
  local dir="$FAKE_RELEASE_DIR/$1" zip="ai-exporter-$2.zip" azip="ai-exporter-azure-$2.zip"
  local params='"parameters": {"gatewaySources": {"type": "array"}, "gatewayAccountMap": {"type": "array"}, "existingOutputAccount": {"type": "string"}}'
  [ "${5:-yes}" = "yes" ] || params='"parameters": {"existingOutputAccount": {"type": "string"}}'
  mkdir -p "$dir"
  printf '%s' "zip bytes of $2" > "$dir/$zip"
  printf 'AWSTemplateFormatVersion: "2010-09-09"\n' > "$dir/ai-exporter-template.yaml"
  printf '%s' "${3:-azure package of $2}" > "$dir/$azip"
  printf '{"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#", "version": "%s", %s}\n' "$2" "$params" \
    > "$dir/ai-exporter-azure-template.json"
  if [ "${4:-yes}" = "yes" ]; then
    printf '{"tag": "%s", "version": "%s", "zip_file": "%s", "zip_sha256": "%s", "template_file": "ai-exporter-template.yaml", "template_sha256": "%s", "azure_zip_file": "%s", "azure_zip_sha256": "%s", "azure_template_file": "ai-exporter-azure-template.json", "azure_template_sha256": "%s"}\n' \
      "$1" "$2" "$zip" "$(sha "$dir/$zip")" "$(sha "$dir/ai-exporter-template.yaml")" "$azip" "$(sha "$dir/$azip")" \
      "$(sha "$dir/ai-exporter-azure-template.json")" > "$dir/ai-exporter-manifest.json"
  else
    printf '{"tag": "%s", "version": "%s", "zip_file": "%s", "zip_sha256": "%s", "template_file": "ai-exporter-template.yaml", "template_sha256": "%s"}\n' \
      "$1" "$2" "$zip" "$(sha "$dir/$zip")" "$(sha "$dir/ai-exporter-template.yaml")" > "$dir/ai-exporter-manifest.json"
  fi
}

setup_env() {
  T="$(mktemp -d)"
  export FAKE_AZ_LOG="$T/az.log" FAKE_AZ_DIR="$T/az" FAKE_RELEASE_DIR="$T/releases"
  export FAKE_AWS_LOG="$T/curl.log"   # the shared fake curl logs its calls there
  export AI_EXPORTER_RELEASE_BASE="https://example.invalid/releases/download" AI_EXPORTER_DIR="$T/work"
  export AI_EXPORTER_STATE_DIR="$T" PATH="$HERE/fakebin:$PATH"
  export ANTHROPIC_ADMIN_KEY="$ANT_KEY" OPENAI_ADMIN_KEY="$OAI_KEY"
  export AI_EXPORTER_KEY_RETRY_SECONDS=0 AI_EXPORTER_KEY_RETRIES=4
  export TMPDIR="$T/tmp"  # so the temp-key check below looks where the script really writes
  unset AI_EXPORTER_STATE FAKE_AZ_VERSION
  mkdir -p "$FAKE_AZ_DIR" "$TMPDIR" && : > "$FAKE_AZ_LOG"
  make_release ai-exporter-1.0.0 1.0.0
  STATE="$T/.cloudpi-ai-exporter-azure.cloudpi-ai-exporter.state"
  PARAMS="$T/.cloudpi-ai-exporter-azure.cloudpi-ai-exporter.params.state"
}

run() { OUT="$("$SCRIPT" "$@" < /dev/null 2>&1)"; CODE=$?; }
install_ok() { run install --release ai-exporter-1.0.0 --container "$CONTAINER" --location eastus "$@"; }
log_has() { grep -qF -- "$1" "$FAKE_AZ_LOG"; }
params_has() { [ -f "$FAKE_AZ_DIR/params.json" ] && grep -qF -- "\"$1\": {\"value\": $2}" "$FAKE_AZ_DIR/params.json"; }
expect() {  # expect <what> [!] <command...>: a leading ! means the command must fail
  local what="$1" negate=false ok=false; shift
  if [ "${1:-}" = "!" ]; then negate=true; shift; fi
  if "$@"; then ok=true; fi
  if [ "$ok" != "$negate" ]; then return 0; fi
  echo "    expected: $what"; exit 1  # ends this test (each runs in its own subshell), even mid-chain
}
every_change_names_the_subscription() {  # az calls other than version/account id/ad must carry --subscription
  ! grep -v '^az version\|^az account show --query id\|^az ad ' "$FAKE_AZ_LOG" | grep -vqF -- "--subscription $SUB"
}

# ---- usage and checks before anything happens ----

t_help() { run --help; expect "exit 0" [ "$CODE" -eq 0 ] && expect "usage" grep -q "install" <<< "$OUT"; }

t_unknown_command() { run explode; expect "exit 2" [ "$CODE" -eq 2 ]; }

t_install_needs_release_and_container() {
  run install --container "$CONTAINER"; expect "fails without --release" [ "$CODE" -ne 0 ] && expect "names --release" grep -q -- "--release" <<< "$OUT" &&
  run install --release ai-exporter-1.0.0; expect "fails without --container" [ "$CODE" -eq 2 ] && expect "names --container" grep -q -- "--container https://" <<< "$OUT"
}

t_bad_values_refused_before_any_az_call() {
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --schedule "cron(0 6 * * ? *)"
  expect "aws-style schedule refused" [ "$CODE" -eq 2 ] && expect "says NCRONTAB" grep -q "NCRONTAB" <<< "$OUT" &&
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --output-account "Bad_Name"
  expect "bad account name refused" [ "$CODE" -eq 2 ] &&
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --cloudpi-principal-id "not-a-guid"
  expect "bad principal refused" [ "$CODE" -eq 2 ] &&
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --stack "an-extremely-long-stack-name-over-forty-chars"
  expect "long stack refused" [ "$CODE" -eq 2 ] &&
  expect "az never called" [ ! -s "$FAKE_AZ_LOG" ]
}

t_old_azure_cli_refused() {
  export FAKE_AZ_VERSION="2.54.0"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the version" grep -q "2.54.0; 2.64.0 or newer" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create"
}

t_signed_out_cli_refused() {
  touch "$FAKE_AZ_DIR/signed-out"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says az login" grep -q "az login" <<< "$OUT"
}

t_new_resource_group_needs_a_location() {
  run install --release ai-exporter-1.0.0 --container "$CONTAINER"
  expect "refused" [ "$CODE" -ne 0 ] && expect "names --location" grep -q -- "--location" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create"
}

# ---- the release ----

t_bad_tag_refused() { run install --release "../x" --container "$CONTAINER" --location eastus; expect "refused" [ "$CODE" -ne 0 ] && expect "message" grep -q "not a valid tag" <<< "$OUT"; }

t_damaged_package_refused() {
  printf 'tampered' > "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-azure-1.0.0.zip"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says damaged" grep -q "function package is damaged" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create" && expect "nothing uploaded" ! log_has "config-zip"
}

t_damaged_template_refused() {
  printf '{}' > "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-azure-template.json"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says damaged" grep -q "template is damaged" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create"
}

t_release_without_azure_edition_refused() {
  make_release ai-exporter-0.2.0 0.2.0 "" no
  run install --release ai-exporter-0.2.0 --container "$CONTAINER" --location eastus
  expect "refused" [ "$CODE" -ne 0 ] && expect "says no Azure edition" grep -q "has no Azure edition" <<< "$OUT"
}

t_pinned_sha_mismatch_refused() {
  install_ok --expect-sha256 "$(printf '%064d' 0)"
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the pin" grep -q -- "--expect-sha256" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create"
}

# ---- install ----

t_install_creates_the_group_deploys_the_stack_stores_keys_and_uploads_the_code() {
  install_ok --backfill-months 3 --alarm-email ops@example.com
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "group created" log_has "group create --name cloudpi-ai-exporter --location eastus" &&
  expect "stack deployed" log_has "stack group create --name cloudpi-ai-exporter --resource-group cloudpi-ai-exporter" &&
  expect "release template" log_has "ai-exporter-azure-template.json" &&
  expect "unmanaged resources are deleted" log_has "--action-on-unmanage deleteResources" &&
  expect "subscription named on every call" every_change_names_the_subscription &&
  expect "no org id" ! grep -q orgId "$FAKE_AZ_DIR/params.json" && expect "parameters" params_has location '"eastus"' && params_has backfillMonths 3 &&
  params_has enableAnthropic true && params_has enableOpenAI true && params_has schedule '"0 0 6 * * *"' &&
  params_has deployerObjectId '"99999999-8888-7777-6666-555555555555"' && params_has deployerPrincipalType '"User"' &&
  params_has alarmEmail '"ops@example.com"' && params_has uninstalling false &&
  expect "anthropic key stored" [ "$(cat "$FAKE_AZ_DIR/secret-anthropic-admin-key")" = "$ANT_KEY" ] &&
  expect "openai key stored" [ "$(cat "$FAKE_AZ_DIR/secret-openai-admin-key")" = "$OAI_KEY" ] &&
  expect "in the stack's vault" log_has "keyvault secret set --vault-name aiexp-abc123" &&
  expect "keys passed as files" log_has "--file " &&
  expect "package uploaded" grep -q "ai-exporter-azure-1.0.0.zip" "$FAKE_AZ_DIR/deployed-zip" &&
  expect "no remote build" log_has "--build-remote false" &&
  expect "keys stored before the code runs" [ "$(grep -n 'keyvault secret set' "$FAKE_AZ_LOG" | tail -1 | cut -d: -f1)" -lt "$(grep -n 'config-zip' "$FAKE_AZ_LOG" | cut -d: -f1)" ] &&
  expect "to your own account" params_has existingOutputAccount '"acmebilling"' && params_has existingOutputUrl '"https://acmebilling.blob.core.windows.net/"' && params_has outputContainer '"billing"' &&
  expect "says what to enter in CloudPi" grep -q "storage account acmebilling, container billing, folder ai-billing" <<< "$OUT" && expect "no org folder" ! grep -q "org=" <<< "$OUT" &&
  expect "state written" grep -q "SUBSCRIPTION=$SUB" "$STATE" && expect "settings kept" grep -q '"backfillMonths": {"value": 3}' "$PARAMS"
}

t_an_existing_group_is_used_and_its_location_taken() {
  touch "$FAKE_AZ_DIR/rg"
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --resource-group my-rg
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "group not created" ! grep -q "^az group create" "$FAKE_AZ_LOG" &&
  expect "into my-rg" log_has "--resource-group my-rg" && expect "location from the group" params_has location '"westeurope"'
}

t_a_service_principal_installer_gets_its_own_object_id() {
  touch "$FAKE_AZ_DIR/sp"
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "sp object id" params_has deployerObjectId '"12121212-3434-5656-7878-909090909090"' &&
  expect "sp type" params_has deployerPrincipalType '"ServicePrincipal"'
}

t_one_provider_and_cloudpi_access() {
  unset ANTHROPIC_ADMIN_KEY
  touch "$FAKE_AZ_DIR/no-anthropic"
  install_ok --providers openai --cloudpi-principal-id 0f0f0f0f-1111-2222-3333-444444444444 --requester-mode hashed
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "anthropic off" params_has enableAnthropic false &&
  expect "cloudpi reader" params_has cloudPiPrincipalId '"0f0f0f0f-1111-2222-3333-444444444444"' &&
  expect "hashed" params_has requesterMode '"hashed"' &&
  expect "only openai stored" [ ! -f "$FAKE_AZ_DIR/secret-anthropic-admin-key" ] && [ -f "$FAKE_AZ_DIR/secret-openai-admin-key" ]
}

t_key_store_waits_for_the_new_permission() {
  echo 2 > "$FAKE_AZ_DIR/kv-forbidden"   # Key Vault says Forbidden twice while the role assignment spreads
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "waited" grep -q "waiting for the Key Vault permission" <<< "$OUT" &&
  expect "stored in the end" [ -f "$FAKE_AZ_DIR/secret-openai-admin-key" ]
}

t_key_store_waits_while_a_new_vault_is_not_reachable_yet() {
  echo 2 > "$FAKE_AZ_DIR/kv-dns"   # a brand-new vault's DNS name can take a moment to resolve
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "waited" grep -q "waiting for the Key Vault" <<< "$OUT" &&
  expect "stored in the end" [ -f "$FAKE_AZ_DIR/secret-anthropic-admin-key" ]
}

t_a_managed_identity_login_is_refused_clearly() {
  touch "$FAKE_AZ_DIR/mi"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "signed in with a managed identity" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create"
}

t_status_reads_only_json_run_logs_never_folder_entries() {
  install_ok
  run status
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "latest log by .json name" log_has "sort_by([?ends_with(name, '.json')], &properties.lastModified)" &&
  expect "logs of the run by .json name" log_has "[?ends_with(name, '.json')].name"
}

t_key_store_gives_up_on_another_error() {
  touch "$FAKE_AZ_DIR/kv-broken"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "says so" grep -q "could not store the anthropic admin key" <<< "$OUT" &&
  expect "did not wait" ! grep -q "waiting for the Key Vault" <<< "$OUT" && expect "no code uploaded" ! log_has "config-zip"
}

t_a_failed_deploy_stops_before_keys_and_code() {
  touch "$FAKE_AZ_DIR/deploy-fails"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "says where to look" grep -q "deployment stack" <<< "$OUT" &&
  expect "no key stored" ! log_has "keyvault secret set" && expect "no state" [ ! -f "$STATE" ]
}

t_keys_never_appear_in_output_logs_or_state() {
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "not in output" ! grep -qF "$ANT_KEY" <<< "$OUT" && expect "not in output" ! grep -qF "$OAI_KEY" <<< "$OUT" &&
  expect "not on any az command line" ! log_has "$ANT_KEY" && expect "not on any az command line" ! log_has "$OAI_KEY" &&
  expect "not in the state" ! grep -qF "sk-" "$STATE" && expect "not in the settings" ! grep -qF "sk-" "$PARAMS" &&
  expect "not in the template parameters" ! grep -qF "sk-" "$FAKE_AZ_DIR/params.json" &&
  expect "temp key file removed" [ ! -e "$(cat "$FAKE_AZ_DIR/last-key-path")" ] &&
  expect "no work folder left" [ -z "$(ls -A "$TMPDIR")" ]
}

t_dry_run_changes_nothing() {
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --location eastus --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "says dry run" grep -q "dry run finished" <<< "$OUT" &&
  expect "shows the parameters" grep -q "parameter location=\"eastus\"" <<< "$OUT" &&
  expect "no group created" ! grep -q "^az group create" "$FAKE_AZ_LOG" && expect "no stack deployed" [ ! -f "$FAKE_AZ_DIR/stack" ] &&
  expect "no key stored" ! log_has "keyvault secret set" && expect "no code uploaded" ! log_has "config-zip" &&
  expect "no state" [ ! -f "$STATE" ] && expect "no key in the output" ! grep -qF "$OAI_KEY" <<< "$OUT"
}

t_a_second_install_in_another_group_needs_another_stack() {
  install_ok
  run install --release ai-exporter-1.0.0 --container "$CONTAINER" --location eastus --resource-group other-rg
  expect "refused" [ "$CODE" -ne 0 ] && expect "says use --stack" grep -q -- "--stack <another name>" <<< "$OUT"
}

# ---- your own storage account ----

BILLING_ID="/subscriptions/$SUB/resourceGroups/data-rg/providers/Microsoft.Storage/storageAccounts/acmebilling/blobServices/default/containers/billing"

t_roles_are_given_on_your_container_only() {
  install_ok --cloudpi-principal-id 0f0f0f0f-1111-2222-3333-444444444444
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "the function writes" log_has "role assignment create --assignee-object-id abababab-cdcd-efef-0101-232323232323 --assignee-principal-type ServicePrincipal --role ba92f5b4-2d11-453d-a403-e96b0029c9fe --scope $BILLING_ID --output none" &&
  expect "you read" log_has "--assignee-object-id 99999999-8888-7777-6666-555555555555 --assignee-principal-type User --role 2a2b9908-6ea1-4ae2-8e65-a410df84e7d1 --scope $BILLING_ID" &&
  expect "cloudpi reads" log_has "--assignee-object-id 0f0f0f0f-1111-2222-3333-444444444444 --assignee-principal-type ServicePrincipal --role 2a2b9908-6ea1-4ae2-8e65-a410df84e7d1 --scope $BILLING_ID" &&
  expect "nothing wider" [ "$(grep -c "role assignment create" "$FAKE_AZ_LOG")" -eq 3 ] &&
  expect "the account itself is never changed" ! grep -qE "storage (account|container|container-rm) (create|update|delete)" "$FAKE_AZ_LOG"
}

t_no_right_to_give_roles_stops_before_anything_is_deployed() {
  touch "$FAKE_AZ_DIR/role-fails"; install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says what is needed" grep -q "Owner or User Access Administrator" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "stack group create"
}

t_the_account_and_container_must_exist_already() {
  touch "$FAKE_AZ_DIR/no-focus-account"; install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "it must exist already" <<< "$OUT" &&
  rm "$FAKE_AZ_DIR/no-focus-account"; touch "$FAKE_AZ_DIR/no-container"; install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the container" grep -q "has no container billing" <<< "$OUT" &&
  expect "nothing made or deployed" ! grep -qE "group create|stack group create" "$FAKE_AZ_LOG"
}

t_ways_to_name_the_container() {
  run install --release ai-exporter-1.0.0 --location eastus --storage-account acmebilling --container billing
  expect "account and container ($OUT)" [ "$CODE" -eq 0 ] && expect "same" params_has existingOutputAccount '"acmebilling"' &&
  rm -f "$FAKE_AZ_DIR/stack"; run install --release ai-exporter-1.0.0 --location eastus --stack two --container abfss://billing@acmebilling.dfs.core.windows.net/
  expect "abfss ($OUT)" [ "$CODE" -eq 0 ] &&
  rm -f "$FAKE_AZ_DIR/stack"; run install --release ai-exporter-1.0.0 --location eastus --stack three --container "$CONTAINER/folder"
  expect "no folder" [ "$CODE" -eq 2 ] && expect "points at --output-prefix" grep -q -- "--output-prefix" <<< "$OUT" &&
  rm -f "$FAKE_AZ_DIR/stack"; run install --release ai-exporter-1.0.0 --location eastus --stack three --container "$CONTAINER?sig=secret-token"
  expect "no token" [ "$CODE" -eq 2 ] && expect "not shown" ! grep -q "secret-token" <<< "$OUT" &&
  rm -f "$FAKE_AZ_DIR/stack"; run install --release ai-exporter-1.0.0 --location eastus --stack three --container billing
  expect "account needed" [ "$CODE" -eq 2 ]
}

t_a_flat_or_firewalled_account_is_a_warning() {
  install_ok; expect "no warning" ! grep -qE "Data Lake|firewall" <<< "$OUT" &&
  touch "$FAKE_AZ_DIR/flat" "$FAKE_AZ_DIR/firewall"; install_ok
  expect "still installs ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "not Data Lake Gen2" <<< "$OUT" && grep -q "firewall on" <<< "$OUT"
}

t_reinstalling_needs_no_container() {
  install_ok; run install --release ai-exporter-1.0.0 --location eastus
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "same account" params_has existingOutputAccount '"acmebilling"'
}

t_installing_again_over_an_older_stack_keeps_its_account_and_folders() {
  older_install; run install --release ai-exporter-1.0.0 --location eastus
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "its own account" params_has existingOutputAccount '""' && params_has outputAccountName '"aifocusabc123"' &&
  expect "its container and org" params_has outputContainer '"ai-focus"' && expect "no org id for the new release" ! grep -q orgId "$FAKE_AZ_DIR/params.json" &&
  expect "no roles given by the script" ! log_has "role assignment create" &&
  install_ok
  expect "cannot be moved" [ "$CODE" -ne 0 ] && expect "says so" grep -q "already writes to aifocusabc123/ai-focus" <<< "$OUT"
}

t_a_stack_with_its_own_account_is_never_deployed_over() {   # its outputs unreadable: the last line of defence
  install_ok; touch "$FAKE_AZ_DIR/own"; rm -f "$FAKE_AZ_DIR/params.json"
  run upgrade ai-exporter-1.0.0
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "would delete with its FOCUS files" <<< "$OUT" && expect "not deployed" [ ! -f "$FAKE_AZ_DIR/params.json" ]
}

t_a_release_that_would_make_its_own_account_is_refused() {
  local dir="$FAKE_RELEASE_DIR/ai-exporter-1.0.0"
  printf '{}' > "$dir/ai-exporter-azure-template.json"
  sed -i "s/\"azure_template_sha256\": \"[^\"]*\"/\"azure_template_sha256\": \"$(sha "$dir/ai-exporter-azure-template.json")\"/" "$dir/ai-exporter-manifest.json"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says too old" grep -q "too old for this script" <<< "$OUT" && expect "nothing made" ! grep -qE "group create|role assignment" "$FAKE_AZ_LOG"
}

# ---- day to day ----

t_set_key_stores_only_that_key() {
  install_ok; rm -f "$FAKE_AZ_DIR"/secret-*; : > "$FAKE_AZ_LOG"
  OPENAI_ADMIN_KEY="sk-admin-rotated-test-only" run set-key openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "rotated" [ "$(cat "$FAKE_AZ_DIR/secret-openai-admin-key")" = "sk-admin-rotated-test-only" ] &&
  expect "anthropic untouched" [ ! -f "$FAKE_AZ_DIR/secret-anthropic-admin-key" ] &&
  expect "nothing redeployed" ! log_has "stack group create"
}

t_set_key_for_a_provider_that_is_off_is_refused() {
  unset ANTHROPIC_ADMIN_KEY; touch "$FAKE_AZ_DIR/no-anthropic"; install_ok --providers openai
  ANTHROPIC_ADMIN_KEY="$ANT_KEY" run set-key anthropic
  expect "refused" [ "$CODE" -ne 0 ] && expect "says not turned on" grep -q "not turned on" <<< "$OUT"
}

t_run_now_puts_the_plan_event_on_the_queue() {
  install_ok; : > "$FAKE_AZ_LOG"
  run run-now
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "plan event" [ "$(cat "$FAKE_AZ_DIR/queue-message")" = '{"mode": "plan"}' ] &&
  expect "the run queue of the host account" log_has "storage message put --account-name aihostabc123 --queue-name ai-exporter-runs --auth-mode login"
}

t_status_shows_every_log_of_the_last_run() {
  install_ok
  run status
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "stack state" grep -q "succeeded" <<< "$OUT" &&
  expect "abfss path" grep -q "abfss://billing@acmebilling.dfs.core.windows.net/ai-billing/" <<< "$OUT" &&
  expect "failed log shown" grep -q '"status": "failed", "provider": "anthropic"' <<< "$OUT" &&
  expect "ok log shown" grep -q '"status": "ok", "provider": "openai"' <<< "$OUT"
}

t_status_before_any_run() {
  install_ok; touch "$FAKE_AZ_DIR/no-runs"
  run status
  expect "exit 0" [ "$CODE" -eq 0 ] && expect "none yet" grep -q "last run: none yet" <<< "$OUT"
}

t_commands_without_an_install_say_so() {
  run status
  expect "fails" [ "$CODE" -ne 0 ] && expect "says install first" grep -q "install first" <<< "$OUT"
}

t_upgrade_redeploys_the_new_template_with_the_same_settings_and_new_code() {
  install_ok --backfill-months 4 --cloudpi-principal-id 0f0f0f0f-1111-2222-3333-444444444444
  make_release ai-exporter-1.1.0 1.1.0
  rm -f "$FAKE_AZ_DIR/params.json" "$FAKE_AZ_DIR"/secret-*
  run upgrade ai-exporter-1.1.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "same settings" params_has backfillMonths 4 && params_has cloudPiPrincipalId '"0f0f0f0f-1111-2222-3333-444444444444"' &&
  params_has location '"eastus"' &&
  expect "new code" grep -q "ai-exporter-azure-1.1.0.zip" "$FAKE_AZ_DIR/deployed-zip" &&
  expect "keys not touched" ! ls "$FAKE_AZ_DIR"/secret-* > /dev/null 2>&1 &&
  expect "release recorded" grep -q "RELEASE=ai-exporter-1.1.0" "$STATE"
}

# ---- uninstall ----

older_install() {  # what an install by an older release leaves: a storage account of the stack's own, and an org id
  install_ok; touch "$FAKE_AZ_DIR/own"
  sed -i -e '/"existingOutput/d' -e 's/^  "location": .*/&\n  "orgId": {"value": "44"},/' -e 's/"outputContainer": {"value": "[^"]*"/"outputContainer": {"value": "ai-focus"/' "$PARAMS" "$FAKE_AZ_DIR/deployed.json"
  sed -i '/^OUTPUT_CONTAINER_ID=/d' "$STATE"
  sed -i 's/"parameters": {/&"orgId": {"type": "string"}, /' "$T/work/ai-exporter-1.0.0/ai-exporter-azure-template.json"   # the template it was installed with
  : > "$FAKE_AZ_LOG"
}

t_uninstall_never_touches_your_own_account() {
  install_ok; : > "$FAKE_AZ_LOG"
  run uninstall --yes --delete-data
  expect "refused" [ "$CODE" -ne 0 ] && expect "says it is yours" grep -q "is your own" <<< "$OUT" &&
  expect "nothing deleted" ! grep -qE "group delete|assignment delete|stack group create" "$FAKE_AZ_LOG" &&
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "function's access removed" log_has "role assignment delete --assignee abababab-cdcd-efef-0101-232323232323 --role ba92f5b4-2d11-453d-a403-e96b0029c9fe --scope $BILLING_ID" &&
  expect "stack deleted" log_has "stack group delete --name cloudpi-ai-exporter --resource-group cloudpi-ai-exporter --action-on-unmanage deleteResources" &&
  expect "says kept" grep -q "acmebilling and its FOCUS files are kept" <<< "$OUT" && expect "state removed" [ ! -f "$STATE" ]
}

t_uninstall_stops_if_the_stack_manages_a_storage_account_after_all() {
  install_ok; touch "$FAKE_AZ_DIR/own"; : > "$FAKE_AZ_LOG"
  run uninstall --yes
  expect "refused" [ "$CODE" -ne 0 ] && expect "stack kept" ! log_has "stack group delete"
}

t_uninstall_needs_confirmation() {
  install_ok
  run uninstall
  expect "refused without a terminal" [ "$CODE" -ne 0 ] && expect "asks for --yes" grep -q -- "--yes" <<< "$OUT" &&
  expect "nothing deleted" ! log_has "stack group delete"
}

t_uninstall_of_an_older_install_keeps_the_focus_files() {
  older_install
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "redeployed in uninstall mode" grep -q '"uninstalling": {"value": true}' "$FAKE_AZ_DIR/uninstall-params.json" &&
  expect "same settings" grep -q '"orgId": {"value": "44"}' "$FAKE_AZ_DIR/uninstall-params.json" &&
  expect "then detached, not deleted" log_has "stack group delete --name cloudpi-ai-exporter --resource-group cloudpi-ai-exporter --action-on-unmanage detachAll" &&
  expect "never deleteAll" ! log_has "deleteAll" &&
  expect "vault purged" log_has "keyvault purge --name aiexp-abc123 --location eastus" &&
  expect "says kept" grep -q "aifocusabc123 and its FOCUS files are kept" <<< "$OUT" &&
  expect "state removed" [ ! -f "$STATE" ] && [ ! -f "$PARAMS" ]
}

t_uninstall_with_delete_data_deletes_everything() {
  older_install
  run uninstall --yes --delete-data
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "deleteAll" log_has "stack group delete --name cloudpi-ai-exporter --resource-group cloudpi-ai-exporter --action-on-unmanage deleteAll" &&
  expect "no uninstall-mode deploy" [ ! -f "$FAKE_AZ_DIR/uninstall-params.json" ] &&
  expect "resource group kept" ! grep -q "^az group delete" "$FAKE_AZ_LOG"
}

t_a_failed_purge_only_warns() {
  install_ok; touch "$FAKE_AZ_DIR/purge-fails"
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "could not be purged" <<< "$OUT"
}

t_uninstall_dry_run_deletes_nothing() {
  older_install
  run uninstall --yes --delete-data --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "stack still there" [ -f "$FAKE_AZ_DIR/stack" ] &&
  expect "state kept" [ -f "$STATE" ]
}

# ---- gateway sources (spec 147 Task 26a) ----

PRINCIPAL="abababab-cdcd-efef-0101-232323232323"
LOGS_ID="/subscriptions/$SUB/resourceGroups/logs-rg/providers/Microsoft.Storage/storageAccounts/acmellmlogs/blobServices/default/containers/litellm-logs"
GW_STATE_FILE() { echo "$T/.cloudpi-ai-exporter-azure.cloudpi-ai-exporter.gateway.state"; }
add_gw() { run add-gateway-source --name "${1:-litellm}" --type litellm --storage-account acmellmlogs --container "${2:-litellm-logs}" "${@:3}"; }
gw_param_has() { grep -F '"gatewaySources"' "$FAKE_AZ_DIR/params.json" | grep -qF -- "$1"; }
map_param_has() { grep -F '"gatewayAccountMap"' "$FAKE_AZ_DIR/params.json" | grep -qF -- "$1"; }
grants() { grep -c "^az role assignment create" "$FAKE_AZ_LOG"; }
revokes() { grep -c "^az role assignment delete" "$FAKE_AZ_LOG"; }

t_gateway_commands_need_an_install() {
  add_gw litellm litellm-logs --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "says install first" grep -q "no install found" <<< "$OUT"
}

t_add_gateway_source_grants_the_container_and_redeploys_with_the_source() {
  install_ok; : > "$FAKE_AZ_LOG"
  add_gw litellm litellm-logs --openai-projects proj_1,proj_2 --no-person-ids admin
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "read access on that container only" log_has "role assignment create --assignee-object-id $PRINCIPAL --assignee-principal-type ServicePrincipal --role 2a2b9908-6ea1-4ae2-8e65-a410df84e7d1 --scope $LOGS_ID --output none --subscription $SUB" &&
  expect "source in the template" gw_param_has '{"name":"litellm","type":"litellm","storage":"blob","account":"acmellmlogs","bucket":"litellm-logs","prefix":"","scope":{"openai":{"projects":["proj_1","proj_2"]}},"no_person_ids":["admin"]}' &&
  expect "empty account map" map_param_has '"gatewayAccountMap": {"value": []}' &&
  expect "the install's own deployer kept" params_has deployerObjectId '"99999999-8888-7777-6666-555555555555"' &&
  expect "other settings kept" params_has location '"eastus"' &&
  expect "code not uploaded again" ! log_has "config-zip" &&
  expect "every call names the subscription" every_change_names_the_subscription &&
  run list-gateway-sources
  expect "listed" grep -q "litellm: litellm logs at abfss://litellm-logs@acmellmlogs.dfs.core.windows.net/" <<< "$OUT"
}

t_gateway_values_refused_before_any_az_call() {
  install_ok; : > "$FAKE_AZ_LOG"
  run add-gateway-source --name litellm --type litellm --storage-account Bad_Name --container c1 --openai-all
  expect "bad account refused" [ "$CODE" -eq 2 ] &&
  run add-gateway-source --name litellm --type litellm --storage-account acmellmlogs --openai-all
  expect "container required" [ "$CODE" -eq 2 ] && expect "names --container" grep -q -- "--container" <<< "$OUT" &&
  add_gw litellm litellm-logs --openai-all --openai-projects p1
  expect "one scope per provider" [ "$CODE" -eq 2 ] &&
  add_gw litellm litellm-logs --openai-all --log-subscription not-a-guid
  expect "bad subscription refused" [ "$CODE" -eq 2 ] &&
  expect "az never called" [ ! -s "$FAKE_AZ_LOG" ]
}

t_an_unknown_log_account_is_refused_before_any_change() {
  install_ok; : > "$FAKE_AZ_LOG"; touch "$FAKE_AZ_DIR/no-log-account"; rm -f "$FAKE_AZ_DIR/params.json"
  add_gw litellm litellm-logs --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "points at --log-subscription" grep -q -- "--log-subscription" <<< "$OUT" &&
  expect "no role" [ "$(grants)" -eq 0 ] && expect "no deploy" [ ! -f "$FAKE_AZ_DIR/params.json" ] &&
  expect "nothing saved" [ ! -f "$(GW_STATE_FILE)" ]
}

t_a_log_account_in_another_subscription() {
  install_ok
  add_gw litellm litellm-logs --openai-all --log-subscription 77777777-2222-3333-4444-555555555555
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "looked up there" log_has "storage account show --name acmellmlogs --subscription 77777777-2222-3333-4444-555555555555" &&
  expect "granted there" log_has "--scope /subscriptions/77777777-2222-3333-4444-555555555555/resourceGroups/logs-rg/"
}

t_a_refused_role_grant_changes_nothing() {
  install_ok; touch "$FAKE_AZ_DIR/role-fails"; rm -f "$FAKE_AZ_DIR/params.json"
  add_gw litellm litellm-logs --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "says what role is needed" grep -q "User Access Administrator" <<< "$OUT" &&
  expect "no deploy" [ ! -f "$FAKE_AZ_DIR/params.json" ] && expect "nothing saved" [ ! -f "$(GW_STATE_FILE)" ]
}

t_an_old_release_without_gateways_is_refused() {
  make_release ai-exporter-0.9.0 0.9.0 "" yes no
  run install --release ai-exporter-0.9.0 --container "$CONTAINER" --location eastus
  expect "installed ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "an old template gets no gateway parameters" ! grep -q gatewaySources "$FAKE_AZ_DIR/params.json" &&
  : > "$FAKE_AZ_LOG" && add_gw litellm litellm-logs --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "says upgrade" grep -q "upgrade it first" <<< "$OUT" &&
  expect "no role" [ "$(grants)" -eq 0 ]
}

t_overlapping_scopes_are_refused() {
  install_ok
  add_gw one litellm-logs --openai-projects p1,p2; expect "first ok ($OUT)" [ "$CODE" -eq 0 ] &&
  add_gw two other-logs --openai-projects p2
  expect "refused" [ "$CODE" -ne 0 ] && expect "says overlap" grep -q "overlap the gateway source one" <<< "$OUT" &&
  add_gw three other-logs --anthropic-all
  expect "another provider is fine ($OUT)" [ "$CODE" -eq 0 ]
}

t_add_needs_a_new_name_and_set_an_existing_one() {
  install_ok
  run set-gateway-source --name litellm --type litellm --storage-account acmellmlogs --container litellm-logs --openai-all
  expect "set refused" [ "$CODE" -ne 0 ] && expect "says add" grep -q "use add-gateway-source" <<< "$OUT" &&
  add_gw litellm litellm-logs --openai-all && add_gw litellm litellm-logs --openai-all
  expect "second add refused" [ "$CODE" -ne 0 ] && expect "says set" grep -q "use set-gateway-source" <<< "$OUT"
}

t_set_moves_the_read_access_to_the_new_container() {
  install_ok; add_gw litellm litellm-logs --openai-all
  run set-gateway-source --name litellm --type litellm --storage-account acmellmlogs --container new-logs --openai-all
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "new container granted" log_has "--scope ${LOGS_ID%/litellm-logs}/new-logs --output none" &&
  expect "old container revoked" log_has "role assignment delete --assignee $PRINCIPAL --role 2a2b9908-6ea1-4ae2-8e65-a410df84e7d1 --scope $LOGS_ID --output none" &&
  expect "template has the new container" gw_param_has '"bucket":"new-logs"'
}

t_remove_drops_the_source_its_account_map_and_its_read_access() {
  install_ok; add_gw litellm litellm-logs --openai-all
  run add-account-map --source litellm --provider openai --account proj_1 --key-alias team-a
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "map in the template" map_param_has '{"source":"litellm","provider":"openai","account":"proj_1","match":{"key_alias":"team-a"}}' &&
  run remove-gateway-source --name litellm
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "no source" gw_param_has '"gatewaySources": {"value": []}' &&
  expect "no map" map_param_has '"gatewayAccountMap": {"value": []}' &&
  expect "read access removed" [ "$(revokes)" -eq 1 ] &&
  run list-gateway-sources
  expect "none left" grep -q "no gateway sources" <<< "$OUT"
}

t_a_container_read_by_two_sources_keeps_its_access_until_the_last_goes() {
  install_ok; add_gw one litellm-logs --openai-all; add_gw two litellm-logs --anthropic-all
  run remove-gateway-source --name one
  expect "kept ($OUT)" [ "$(revokes)" -eq 0 ] &&
  run remove-gateway-source --name two
  expect "removed with the last" [ "$(revokes)" -eq 1 ]
}

t_upgrade_keeps_the_gateway_sources() {
  install_ok; add_gw litellm litellm-logs --openai-all
  make_release ai-exporter-1.1.0 1.1.0
  run upgrade ai-exporter-1.1.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "source still there" gw_param_has '"name":"litellm"'
}

t_uninstall_removes_the_log_read_access_first() {
  install_ok; add_gw litellm litellm-logs --openai-all
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "revoked, on the logs and on your container" [ "$(revokes)" -eq 2 ] &&
  expect "before the identity goes" [ "$(grep -n '^az role assignment delete' "$FAKE_AZ_LOG" | tail -1 | cut -d: -f1)" -lt "$(grep -n '^az stack group delete' "$FAKE_AZ_LOG" | cut -d: -f1)" ] &&
  expect "gateway state removed" [ ! -f "$(GW_STATE_FILE)" ]
}

t_gateway_dry_run_changes_nothing() {
  install_ok; cp "$FAKE_AZ_DIR/params.json" "$T/before.json"; : > "$FAKE_AZ_LOG"
  add_gw litellm litellm-logs --openai-all --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no role" [ "$(grants)" -eq 0 ] &&
  expect "no deploy" cmp -s "$T/before.json" "$FAKE_AZ_DIR/params.json" &&
  expect "nothing saved" [ ! -f "$(GW_STATE_FILE)" ] && expect "shows the source" grep -q "gatewaySources" <<< "$OUT"
}

# ---- runner ----
# ---------- Langfuse sources (spec 147, langfuse-plan 4.8 - 4.9) ----------

add_lf() { run add-gateway-source --name langfuse-prod --type langfuse --storage-account acmellmlogs --container langfuse-export --prefix cloudpi-export/cmproj01 --openai-projects proj_1 "$@"; }

t_add_a_langfuse_source() {
  install_ok; : > "$FAKE_AZ_LOG"
  add_lf --connection openai-acme=openai --connection anthropic-acme=anthropic --agent-key bot --slice-keys owner,env
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source in the template" gw_param_has '{"name":"langfuse-prod","type":"langfuse","storage":"blob","account":"acmellmlogs","bucket":"langfuse-export","prefix":"cloudpi-export/cmproj01","scope":{"openai":{"projects":["proj_1"]}},"langfuse":{"connections":{"openai-acme":"openai","anthropic-acme":"anthropic"},"agent_key":"bot","slice_keys":["owner","env"]}}' &&
  expect "read access on that container" log_has "role assignment create" &&
  expect "template parameters are valid JSON" python -c "import json, sys; json.load(open(sys.argv[1]))" "$FAKE_AZ_DIR/params.json"
}

t_bad_langfuse_sources_are_refused_before_anything_changes() {
  install_ok; : > "$FAKE_AZ_LOG"
  local bad
  for bad in "" "--connection openai-acme" "--connection openai-acme=azure" "--connection a=openai --connection a=openai"; do
    eval "add_lf $bad"
    expect "refused: $bad ($OUT)" [ "$CODE" -ne 0 ] && expect "nothing changed: $bad" ! log_has "role assignment create" || return 1
  done
  run add-gateway-source --name langfuse-prod --type langfuse --storage-account acmellmlogs --container langfuse-export --openai-projects proj_1 --connection a=openai
  expect "a prefix is required" [ "$CODE" -ne 0 ] && expect "says project id" grep -q "project id" <<< "$OUT" &&
  add_gw litellm litellm-logs --openai-projects proj_2 --connection a=openai
  expect "litellm takes no connections" [ "$CODE" -ne 0 ]
}

t_langfuse_account_map_matches_on_the_connection() {
  install_ok && add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --connection openai-acme
  expect "added ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "map" map_param_has '{"source":"langfuse-prod","provider":"openai","account":"proj_1","match":{"connection":"openai-acme"}}' &&
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --key-alias x
  expect "litellm match refused for langfuse" [ "$CODE" -ne 0 ]
}

t_a_source_with_an_account_map_keeps_its_type() {
  install_ok && add_gw litellm litellm-logs --openai-projects proj_a
  run add-account-map --source litellm --provider openai --account proj_a --model-id openai-proj-a
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name litellm --type langfuse --storage-account acmellmlogs --container litellm-logs --prefix gateway-logs --connection openai-acme=openai --openai-projects proj_a
  expect "type change refused" [ "$CODE" -ne 0 ] && expect "says remove and add" grep -q "remove it" <<< "$OUT"
}

t_a_langfuse_account_map_names_one_of_its_connections() {
  install_ok && add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --connection openai-other
  expect "unknown connection refused" [ "$CODE" -ne 0 ] && expect "says so" grep -q "not one of" <<< "$OUT" &&
  run add-account-map --source langfuse-prod --provider anthropic --account wrkspc_1 --connection openai-acme
  expect "wrong provider refused" [ "$CODE" -ne 0 ]
}

t_a_langfuse_connection_moved_to_the_other_provider_loses_its_old_account_map_entry() {  # review 2026-12-04
  install_ok && add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --connection openai-acme
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name langfuse-prod --type langfuse --storage-account acmellmlogs --container langfuse-export --prefix cloudpi-export/cmproj01 --openai-projects proj_1 --connection openai-acme=anthropic --anthropic-all
  expect "set ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no longer lists that connection" <<< "$OUT" &&
  expect "entry gone" ! grep -q '"connection":"openai-acme"' "$(GW_STATE_FILE)" &&
  expect "no message written into the state" ! grep -q "WARN\|no longer lists" "$(GW_STATE_FILE)"
}

# ---------- review 2026-12-04 ----------

t_gateway_projects_and_keys_of_one_provider_are_refused() {
  install_ok && add_gw litellm litellm-logs --openai-projects proj_1
  add_gw keys-gw other-logs --openai-keys key_in_proj_1
  expect "refused" [ "$CODE" -ne 0 ] && expect "says same kind of scope" grep -q "same kind of scope" <<< "$OUT"
}

t_the_same_account_map_entry_twice_changes_nothing() {
  install_ok && add_gw litellm litellm-logs --openai-projects proj_1
  run add-account-map --source litellm --provider openai --account proj_1 --model-id dep-1
  expect "added ($OUT)" [ "$CODE" -eq 0 ] && : > "$FAKE_AZ_LOG" &&
  run add-account-map --source litellm --provider openai --account proj_1 --model-id dep-1
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "says already there" grep -q "already there" <<< "$OUT" &&
  expect "no redeploy" ! log_has "stack group create"
}

t_a_failed_redeploy_takes_back_the_read_access_just_given() {
  install_ok; touch "$FAKE_AZ_DIR/deploy-fails"; : > "$FAKE_AZ_LOG"
  add_gw litellm litellm-logs --openai-projects proj_1
  expect "failed" [ "$CODE" -ne 0 ] && expect "granted first" log_has "role assignment create" &&
  expect "then removed" log_has "role assignment delete" && expect "says so" grep -q "removing the read access just given" <<< "$OUT"
}

t_an_upgrade_by_someone_else_keeps_the_installs_deployer() {  # review 2026-12-04
  install_ok
  expect "installed as the user ($OUT)" params_has deployerObjectId '"99999999-8888-7777-6666-555555555555"' &&
  touch "$FAKE_AZ_DIR/sp" && make_release ai-exporter-1.1.0 1.1.0 &&
  run upgrade ai-exporter-1.1.0
  expect "upgraded ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "the original deployer kept" params_has deployerObjectId '"99999999-8888-7777-6666-555555555555"' &&
  expect "and its type" params_has deployerPrincipalType '"User"' && expect "says so" grep -q "keeping the install's deployer" <<< "$OUT"
}

# ---------- a gateway from its log location only ----------

LOGS_URL="https://acmellmlogs.blob.core.windows.net/litellm-logs"

t_add_a_gateway_with_only_its_logs() {
  install_ok; : > "$FAKE_AZ_LOG"
  run add-gateway-source --logs "$LOGS_URL"
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source" gw_param_has '[{"name":"litellm","type":"litellm","storage":"blob","account":"acmellmlogs","bucket":"litellm-logs","prefix":"","scope":{"anthropic":"all","openai":"all"}}]' &&
  expect "says what it splits" grep -q "every bill line of: OpenAI Anthropic" <<< "$OUT" && expect "one grant" [ "$(grants)" -eq 1 ] &&
  run add-gateway-source --logs "$LOGS_URL/other"
  expect "a second one needs a name" [ "$CODE" -ne 0 ] && expect "says so" grep -q -- "--name <another name>" <<< "$OUT" &&
  run add-gateway-source --logs "$LOGS_URL/other" --name second
  expect "and its own scope" [ "$CODE" -ne 0 ] && expect "says so" grep -q "give each its own scope" <<< "$OUT" &&
  run remove-gateway-source
  expect "the only one needs no name ($OUT)" [ "$CODE" -eq 0 ]
}

t_log_locations() {
  install_ok
  run add-gateway-source --logs "abfss://litellm-logs@acmellmlogs.dfs.core.windows.net/a/b/"
  expect "abfss ($OUT)" [ "$CODE" -eq 0 ] && expect "folder" gw_param_has '"bucket":"litellm-logs","prefix":"a/b"' || return 1
  local bad
  for bad in acmellmlogs s3://x/y https://acmellmlogs.blob.core.windows.net "$LOGS_URL//x"; do
    run add-gateway-source --name two --logs "$bad"; expect "refused: $bad ($OUT)" [ "$CODE" -eq 2 ]
  done
  run add-gateway-source --logs "$LOGS_URL" --container x; expect "not both" [ "$CODE" -eq 2 ]
}

t_changing_where_the_logs_are_keeps_the_scope() {
  install_ok; add_gw litellm litellm-logs --openai-projects proj_1
  run set-gateway-source --logs https://acmellmlogs.blob.core.windows.net/new-logs/folder
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "new place, same scope" gw_param_has '"bucket":"new-logs","prefix":"folder","scope":{"openai":{"projects":["proj_1"]}}'
}

t_langfuse_splits_only_the_providers_of_its_connections() {
  install_ok; run add-gateway-source --logs "$LOGS_URL/export/proj" --connection oai=openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "langfuse, openai only" gw_param_has '"type":"langfuse"' && gw_param_has '"scope":{"openai":"all"}'
}

t_an_empty_log_folder_is_a_warning_and_a_missing_container_is_refused() {
  install_ok; touch "$FAKE_AZ_DIR/no-files"; run add-gateway-source --logs "$LOGS_URL/typo"
  expect "still added ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no log files seen in acmellmlogs/litellm-logs/typo/" <<< "$OUT" &&
  touch "$FAKE_AZ_DIR/no-container"; run set-gateway-source --logs "$LOGS_URL"
  expect "refused" [ "$CODE" -ne 0 ] && expect "says so" grep -q "has no container" <<< "$OUT"
}

t_reinstalling_keeps_the_folder() {
  install_ok --output-prefix custom; run install --release ai-exporter-1.0.0 --location eastus
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "same folder" params_has outputPrefix '"custom"'
}

t_nothing_is_deployed_or_deleted_when_the_stacks_storage_cannot_be_checked() {
  install_ok; touch "$FAKE_AZ_DIR/stack-list-fails"; rm -f "$FAKE_AZ_DIR/params.json"
  run upgrade ai-exporter-1.0.0
  expect "upgrade refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "could not check which storage" <<< "$OUT" && expect "not deployed" [ ! -f "$FAKE_AZ_DIR/params.json" ] &&
  run uninstall --yes
  expect "uninstall refused" [ "$CODE" -ne 0 ] && expect "not deleted" ! log_has "stack group delete"
}

t_upgrading_an_older_release_says_the_folder_moves() {
  install_ok; make_release ai-exporter-1.1.0 1.1.0
  run upgrade ai-exporter-1.1.0
  expect "not from a new release" ! grep -q "Change the folder in CloudPi" <<< "$OUT" &&
  sed -i 's/^RELEASE=.*/RELEASE=ai-exporter-0.4.0/' "$STATE" && run upgrade ai-exporter-1.1.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "Change the folder in CloudPi to ai-billing, or its costs stop updating" <<< "$OUT" &&
  sed -i 's/^RELEASE=.*/RELEASE=ai-exporter-0.4.0/' "$STATE"
  install_ok; expect "a second install warns too" grep -q "Change the folder in CloudPi" <<< "$OUT"
}

t_an_unknown_org_id_option_is_refused() {
  run install --release ai-exporter-1.0.0 --org-id 44
  expect "refused" [ "$CODE" -ne 0 ] && expect "names it" grep -q -- "--org-id" <<< "$OUT"
}

t_bedrock_is_only_in_the_aws_edition() {
  install_ok --providers aws-bedrock
  expect "refused" [ "$CODE" -ne 0 ] && expect "says where" grep -q "AWS edition" <<< "$OUT"
}

TESTS="${TESTS:-$(declare -F | awk '{print $3}' | grep '^t_')}"   # TESTS="t_one t_two" runs only those
for t in $TESTS; do
  if ( setup_env; "$t" ); then PASS=$((PASS + 1)); echo "ok   $t"; else FAIL=$((FAIL + 1)); FAILED+=("$t"); echo "FAIL $t"; fi
done
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || { printf '  %s\n' "${FAILED[@]}"; exit 1; }
