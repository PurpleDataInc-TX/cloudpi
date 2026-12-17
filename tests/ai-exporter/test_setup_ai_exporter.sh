#!/usr/bin/env bash
# =============================================================================
# Tests for setup-ai-exporter.sh. They run the real script against a fake `aws` and `curl` (tests/ai-exporter/
# fakebin), so nothing real is downloaded or changed. Run:  bash tests/ai-exporter/test_setup_ai_exporter.sh
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../setup-ai-exporter.sh"
ANT_KEY="sk-ant-admin01-test-only-not-a-real-key"
OAI_KEY="sk-admin-test-only-not-a-real-key"
PASS=0 FAIL=0 FAILED=()

sha() { sha256sum "$1" | cut -d' ' -f1; }

make_release() {  # make_release <tag> <version> [zip content]
  local dir="$FAKE_RELEASE_DIR/$1" zip="ai-exporter-$2.zip"
  mkdir -p "$dir"
  printf '%s' "${3:-zip bytes of $2}" > "$dir/$zip"
  printf 'AWSTemplateFormatVersion: "2010-09-09"\n# version %s\n# ExistingBucketName\n%s' "$2" "${4-# EnableAwsBedrock
}" > "$dir/ai-exporter-template.yaml"
  cat > "$dir/ai-exporter-manifest.json" <<EOF
{"tag": "$1", "version": "$2", "zip_file": "$zip", "zip_sha256": "$(sha "$dir/$zip")",
 "template_file": "ai-exporter-template.yaml", "template_sha256": "$(sha "$dir/ai-exporter-template.yaml")"}
EOF
}

setup_env() {
  T="$(mktemp -d)"
  export FAKE_AWS_LOG="$T/aws.log" FAKE_AWS_DIR="$T/aws" FAKE_RELEASE_DIR="$T/releases"
  export AI_EXPORTER_RELEASE_BASE="https://example.invalid/releases/download" AI_EXPORTER_DIR="$T/work"
  export AI_EXPORTER_STATE="$T/state" AWS_REGION="us-east-1" PATH="$HERE/fakebin:$PATH"
  export ANTHROPIC_ADMIN_KEY="$ANT_KEY" OPENAI_ADMIN_KEY="$OAI_KEY"
  export TMPDIR="$T/tmp"  # so the temp-key check below looks where the script really writes
  mkdir -p "$FAKE_AWS_DIR" "$TMPDIR" && : > "$FAKE_AWS_LOG"
  touch "$FAKE_AWS_DIR/bucket-acme-billing"
  make_release ai-exporter-1.0.0 1.0.0
}

run() { OUT="$("$SCRIPT" "$@" < /dev/null 2>&1)"; CODE=$?; }
install_ok() { run install --release ai-exporter-1.0.0 --bucket acme-billing "$@"; }
install_older() {  # a stack an older release installed: it created its own buckets
  touch "$FAKE_AWS_DIR/stack" "$FAKE_AWS_DIR/bucket-cloudpi-ai-focus-123456789012-us-east-1" "$FAKE_AWS_DIR/bucket-cloudpi-ai-exporter-code-123456789012-us-east-1"
  run install --release ai-exporter-1.0.0 "$@"
}
log_has() { grep -qF -- "$1" "$FAKE_AWS_LOG"; }
params_has() { [ -f "$FAKE_AWS_DIR/deploy-params.json" ] && grep -qF -- "\"$1" "$FAKE_AWS_DIR/deploy-params.json"; }
expect() {  # expect <what> [!] <command...>: a leading ! means the command must fail
  local what="$1" negate=false ok=false; shift
  if [ "${1:-}" = "!" ]; then negate=true; shift; fi
  if "$@"; then ok=true; fi
  if [ "$ok" != "$negate" ]; then return 0; fi
  echo "    expected: $what"; exit 1  # ends this test (each runs in its own subshell), even mid-chain
}

t_help() { run --help; expect "exit 0" [ "$CODE" -eq 0 ] && expect "usage" grep -q "install" <<< "$OUT"; }

t_unknown_command() { run explode; expect "exit 2" [ "$CODE" -eq 2 ]; }

t_install_needs_release_and_bucket() {
  run install --bucket acme-billing; expect "fails without --release" [ "$CODE" -ne 0 ] && expect "names --release" grep -q -- "--release" <<< "$OUT" &&
  run install --release ai-exporter-1.0.0; expect "fails without --bucket" [ "$CODE" -ne 0 ] && expect "names --bucket" grep -q -- "--bucket" <<< "$OUT"
}

t_bad_tag_refused() { run install --release "../x" --bucket acme-billing; expect "refused" [ "$CODE" -ne 0 ] && expect "message" grep -q "not a valid tag" <<< "$OUT"; }

t_damaged_zip_refused() {
  printf 'tampered' > "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-1.0.0.zip"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says damaged" grep -q "damaged" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy" && expect "nothing uploaded" ! log_has "s3 cp"
}

t_install_deploys_and_stores_keys() {
  install_ok --backfill-months 3
  local zsha; zsha="$(sha "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-1.0.0.zip")"
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "no bucket created or changed" ! grep -qE "s3api (create|put)-" "$FAKE_AWS_LOG" &&
  expect "zip uploaded under its sha" log_has "s3://acme-billing/ai-exporter/bundle-$zsha.zip" &&
  expect "stack deployed" log_has "cloudformation deploy --template-file" &&
  expect "stack name" log_has "--stack-name cloudpi-ai-exporter" &&
  expect "IAM capability" log_has "--capabilities CAPABILITY_NAMED_IAM" &&
  expect "parameters from a private file" log_has "--parameter-overrides file://" &&
  expect "no org id" ! params_has "OrgId=" && expect "parameters" params_has "ExistingBucketName=acme-billing" && params_has "CodeBucket=acme-billing" && params_has "CodeKey=ai-exporter/bundle-$zsha.zip" &&
  params_has "EnableAnthropic=true" && params_has "EnableOpenAI=true" && params_has "BackfillMonths=3" &&
  params_has "ScheduleExpression=cron(0 6 * * ? *)" &&
  expect "anthropic key stored" [ "$(cat "$FAKE_AWS_DIR/secret-anthropic-AbCdEf")" = "$ANT_KEY" ] &&
  expect "openai key stored" [ "$(cat "$FAKE_AWS_DIR/secret-openai-GhIjKl")" = "$OAI_KEY" ] &&
  expect "keys passed as files" log_has "--secret-string file://" &&
  expect "dry run of the plan" log_has '{"mode": "plan", "dry_run": true}' &&
  expect "tasks shown" grep -q "anthropic" <<< "$OUT" &&
  expect "says what to enter in CloudPi" grep -q "bucket acme-billing, folder ai-billing" <<< "$OUT" && expect "no org folder" ! grep -q "org=" <<< "$OUT"
}

t_keys_never_appear_in_output_logs_or_state() {
  install_ok
  expect "not in output" ! grep -qF "$ANT_KEY" <<< "$OUT" && expect "not in output" ! grep -qF "$OAI_KEY" <<< "$OUT" &&
  expect "not on any aws command line" ! log_has "$ANT_KEY" && expect "not on any aws command line" ! log_has "$OAI_KEY" &&
  expect "not in the state file" ! grep -qF "sk-" "$AI_EXPORTER_STATE" &&
  expect "temp key files removed" [ -z "$(find "$T" -name 'ai-exporter-key.*' 2>/dev/null)" ]
}

t_state_file_remembers_the_install() {
  install_ok
  expect "release" grep -q "^RELEASE=ai-exporter-1.0.0$" "$AI_EXPORTER_STATE" &&
  expect "stack" grep -q "^STACK=cloudpi-ai-exporter$" "$AI_EXPORTER_STATE" &&
  expect "region" grep -q "^REGION=us-east-1$" "$AI_EXPORTER_STATE"
}

t_openai_only() {
  unset ANTHROPIC_ADMIN_KEY
  touch "$FAKE_AWS_DIR/no-anthropic"
  install_ok --providers openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "anthropic off" params_has "EnableAnthropic=false" &&
  expect "openai on" params_has "EnableOpenAI=true" && expect "no anthropic secret" [ ! -f "$FAKE_AWS_DIR/secret-anthropic-AbCdEf" ]
}

t_default_backfill_is_two_months() {  # spec 147 D-3: 3 months with the current one, like CloudPi onboarding
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "backfill 2" params_has "BackfillMonths=2" &&
  expect "requester mode full" params_has "RequesterMode=full"
}

t_bad_providers_refused() { install_ok --providers vertex; expect "refused" [ "$CODE" -ne 0 ] && expect "message" grep -q "providers" <<< "$OUT"; }

t_missing_key_without_a_terminal_stops_before_deploying() {
  unset OPENAI_ADMIN_KEY
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the variable" grep -q "OPENAI_ADMIN_KEY" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy"
}

t_cloudpi_account_needs_external_id() {
  install_ok --cloudpi-account-id 210987654321
  expect "refused" [ "$CODE" -ne 0 ] && expect "message" grep -q -- "--cloudpi-external-id" <<< "$OUT"
}

t_cloudpi_external_id_is_masked_in_dry_run() {
  install_ok --cloudpi-account-id 210987654321 --cloudpi-external-id ext-secret-123 --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "masked" ! grep -qF "ext-secret-123" <<< "$OUT"
}

t_dry_run_changes_nothing() {
  install_ok --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "shows the deploy" grep -q "(dry run) aws cloudformation deploy" <<< "$OUT" &&
  expect "no deploy ran" ! log_has "cloudformation deploy" && expect "no upload ran" ! log_has "s3 cp" &&
  expect "no secrets stored" [ -z "$(ls "$FAKE_AWS_DIR" | grep secret-)" ] && expect "no state saved" [ ! -f "$AI_EXPORTER_STATE" ] &&
  expect "never claims a change" ! grep -qE "\] (.* key stored|installed\.)" <<< "$OUT" &&
  expect "says what it would do" grep -q "would store the openai admin key" <<< "$OUT" &&
  expect "ends saying nothing changed" grep -q "dry run finished: nothing was changed" <<< "$OUT"
}

t_dry_run_upgrade_and_run_now_claim_nothing() {
  install_ok; : > "$FAKE_AWS_LOG"
  run upgrade ai-exporter-1.0.0 --dry-run
  expect "upgrade exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no 'upgraded' claim" ! grep -q "upgraded to" <<< "$OUT" &&
  expect "says nothing changed" grep -q "dry run finished: nothing was changed" <<< "$OUT" &&
  run run-now --dry-run
  expect "run-now exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no 'run started' claim" ! grep -q "run started" <<< "$OUT" &&
  expect "nothing invoked" ! log_has "lambda invoke --invocation-type Event"
}

t_upgrade_deploys_the_new_zip_and_keeps_settings() {
  install_ok; : > "$FAKE_AWS_LOG"
  make_release ai-exporter-1.1.0 1.1.0
  run upgrade ai-exporter-1.1.0
  local zsha; zsha="$(sha "$FAKE_RELEASE_DIR/ai-exporter-1.1.0/ai-exporter-1.1.0.zip")"
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "new code key" params_has "CodeKey=ai-exporter/bundle-$zsha.zip" &&
  expect "other settings untouched (kept by CloudFormation)" ! params_has "BackfillMonths=" &&
  expect "keys not asked again" ! log_has "put-secret-value" &&
  expect "state updated" grep -q "^RELEASE=ai-exporter-1.1.0$" "$AI_EXPORTER_STATE"
}

t_upgrade_needs_an_install() { run upgrade ai-exporter-1.0.0; expect "refused" [ "$CODE" -ne 0 ] && expect "message" grep -q "install" <<< "$OUT"; }

t_set_key_rotates_one_key() {
  install_ok; export OPENAI_ADMIN_KEY="sk-admin-rotated-test-key"
  run set-key openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "stored" [ "$(cat "$FAKE_AWS_DIR/secret-openai-GhIjKl")" = "sk-admin-rotated-test-key" ]
}

t_run_now_starts_a_plan_without_waiting() {
  install_ok; : > "$FAKE_AWS_LOG"
  run run-now
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "async invoke" log_has "--invocation-type Event" && expect "plan" log_has '{"mode": "plan"}'
}

t_status_shows_stack_and_latest_run() {
  install_ok
  run status
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "stack status" grep -q "CREATE_COMPLETE" <<< "$OUT" &&
  expect "latest run log" grep -q '"provider": "openai"' <<< "$OUT"
}

t_uninstall_asks_and_keeps_data_by_default() {
  install_ok; : > "$FAKE_AWS_LOG"
  run uninstall
  expect "refuses without a terminal or --yes" [ "$CODE" -ne 0 ] && expect "nothing deleted" ! log_has "delete-stack" &&
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "stack deleted" log_has "cloudformation delete-stack --stack-name cloudpi-ai-exporter" &&
  expect "data kept" ! log_has "s3 rm"
}

t_uninstall_delete_data_removes_the_bucket() {
  install_older
  run uninstall --yes --delete-data
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "files removed" log_has "s3 rm s3://cloudpi-ai-focus-123456789012-us-east-1 --recursive" &&
  expect "bucket removed" log_has "s3api delete-bucket --bucket cloudpi-ai-focus-123456789012-us-east-1"
}

# ---------- review fixes (PR #14) ----------

t_dry_run_reports_a_crashing_lambda() {
  touch "$FAKE_AWS_DIR/lambda-error"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "says the dry run failed" grep -q "dry run failed" <<< "$OUT" &&
  expect "shows the function's error" grep -q "ConfigError" <<< "$OUT" &&
  expect "not presented as a plan" ! grep -q "the next run will collect" <<< "$OUT"
}

t_set_key_with_no_key_never_overwrites_the_secret() {
  install_ok; printf 'working-key' > "$FAKE_AWS_DIR/secret-openai-GhIjKl"; : > "$FAKE_AWS_LOG"
  unset OPENAI_ADMIN_KEY
  run set-key openai
  expect "fails" [ "$CODE" -ne 0 ] && expect "names the variable" grep -q "OPENAI_ADMIN_KEY" <<< "$OUT" &&
  expect "secret untouched" [ "$(cat "$FAKE_AWS_DIR/secret-openai-GhIjKl")" = "working-key" ] &&
  expect "nothing stored" ! log_has "put-secret-value"
}

t_flag_without_a_value_is_refused() {
  run install --bucket acme-billing --release; expect "fails with a message" [ "$CODE" -eq 2 ] && expect "names the flag" grep -q -- "--release needs a value" <<< "$OUT" &&
  run install --release --bucket acme-billing; expect "next flag is not taken as the value" [ "$CODE" -eq 2 ] && expect "names the flag" grep -q -- "--release needs a value" <<< "$OUT"
}

t_delete_data_prompt_names_the_billing_files_and_versioned_buckets_are_refused() {
  install_older
  run uninstall --delete-data
  expect "refuses without a terminal" [ "$CODE" -ne 0 ] && expect "warns about the billing files" grep -q "FOCUS billing files" <<< "$OUT" &&
  touch "$FAKE_AWS_DIR/versioned"; : > "$FAKE_AWS_LOG"
  run uninstall --yes --delete-data
  expect "refused" [ "$CODE" -ne 0 ] && expect "says versioning" grep -q "versioning" <<< "$OUT" &&
  expect "stack not deleted first" ! log_has "delete-stack"
}

t_state_is_kept_per_stack() {
  unset AI_EXPORTER_STATE; export AI_EXPORTER_STATE_DIR="$T"
  install_ok && install_ok --stack second-exporter
  expect "two state files" [ -f "$T/.cloudpi-ai-exporter.cloudpi-ai-exporter.state" ] && [ -f "$T/.cloudpi-ai-exporter.second-exporter.state" ] &&
  expect "each remembers its stack" grep -q "^STACK=second-exporter$" "$T/.cloudpi-ai-exporter.second-exporter.state" &&
  run status --stack unknown-stack; expect "unknown stack refused" [ "$CODE" -ne 0 ] && expect "message" grep -q "no install found" <<< "$OUT" &&
  run status --region eu-west-1; expect "different region refused" [ "$CODE" -ne 0 ] && expect "message" grep -q "region" <<< "$OUT"
}

t_external_id_is_never_on_a_command_line() {
  install_ok --cloudpi-account-id 210987654321 --cloudpi-external-id ext-secret-123
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "not on any aws command line" ! log_has "ext-secret-123" &&
  expect "passed in the private file" params_has "CloudPiExternalId=ext-secret-123" &&
  expect "params file removed" [ -z "$(find "$T/tmp" -name 'ai-exporter-params.*' 2>/dev/null)" ]
}

t_expected_sha256_pins_the_release() {
  install_ok --expect-sha256 0000000000000000000000000000000000000000000000000000000000000000
  expect "refused" [ "$CODE" -ne 0 ] && expect "says it does not match" grep -q "does not match --expect-sha256" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy" &&
  install_ok --expect-sha256 "$(sha "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-1.0.0.zip")"
  expect "accepted when it matches ($OUT)" [ "$CODE" -eq 0 ]
}

t_status_shows_every_log_of_the_latest_run() {
  install_ok
  run status
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "anthropic log shown" grep -q '"provider": "anthropic"' <<< "$OUT" &&
  expect "its failure visible" grep -q '"status": "failed"' <<< "$OUT" && expect "openai log shown" grep -q '"provider": "openai"' <<< "$OUT"
}

t_expected_template_sha256_pins_the_template() {
  install_ok --expect-template-sha256 1111111111111111111111111111111111111111111111111111111111111111
  expect "refused" [ "$CODE" -ne 0 ] && expect "says it does not match" grep -q "does not match --expect-template-sha256" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy" &&
  install_ok --expect-template-sha256 "$(sha "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-template.yaml")"              --expect-sha256 "$(sha "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-1.0.0.zip")"
  expect "accepted when both match ($OUT)" [ "$CODE" -eq 0 ]
}

t_key_file_lives_in_the_work_folder_and_is_gone_after() {
  install_ok
  local path; path="$(cat "$FAKE_AWS_DIR/last-key-path")"
  expect "key file was used ($OUT)" [ -n "$path" ] && expect "file removed" [ ! -e "$path" ] &&
  expect "its folder removed too (so Ctrl-C cannot leave it behind)" [ ! -e "$(dirname "$path")" ] &&
  run set-key openai; path="$(cat "$FAKE_AWS_DIR/last-key-path")"
  expect "set-key ok ($OUT)" [ "$CODE" -eq 0 ] && expect "set-key folder removed" [ ! -e "$(dirname "$path")" ]
}

t_setting_with_a_line_break_is_refused() {
  install_ok --alarm-email "$(printf 'ops@example.com
x')"
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the setting" grep -q "AlarmEmail" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy"
}

t_delete_data_stops_when_versioning_cannot_be_checked() {
  install_older; touch "$FAKE_AWS_DIR/versioning-denied"; : > "$FAKE_AWS_LOG"
  run uninstall --yes --delete-data
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "could not check whether the bucket" <<< "$OUT" &&
  expect "stack not deleted" ! log_has "delete-stack" && expect "files not deleted" ! log_has "s3 rm"
}

t_install_in_another_region_does_not_overwrite_the_stack_state() {
  install_ok
  local before; before="$(cat "$AI_EXPORTER_STATE")"
  install_ok --region eu-west-1
  expect "refused" [ "$CODE" -ne 0 ] && expect "points to --stack" grep -q -- "--stack <another name>" <<< "$OUT" &&
  expect "state untouched" [ "$(cat "$AI_EXPORTER_STATE")" = "$before" ]
}

# ---------- gateway sources (spec 147 Phase 7a) ----------

up_has() { [ -f "$FAKE_AWS_DIR/update-params.json" ] && grep -qF -- "$1" "$FAKE_AWS_DIR/update-params.json"; }
add_gw() { run add-gateway-source --name litellm-prod --type litellm --bucket acme-litellm-logs --prefix gateway-logs "$@"; }

t_add_gateway_source_changes_only_the_gateway_parameters() {
  install_ok && add_gw --openai-projects proj_9xY,proj_2 --anthropic-workspaces wrkspc_01
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "stack updated, same template" log_has "cloudformation update-stack" && log_has "--use-previous-template" &&
  expect "IAM capability" log_has "--capabilities CAPABILITY_NAMED_IAM" &&
  expect "waits for it" log_has "cloudformation wait stack-update-complete" &&
  expect "sources" up_has '"ParameterKey":"GatewaySources","ParameterValue":"[{\"name\":\"litellm-prod\",\"type\":\"litellm\",\"storage\":\"s3\",\"bucket\":\"acme-litellm-logs\",\"prefix\":\"gateway-logs\",\"scope\":{\"anthropic\":{\"workspaces\":[\"wrkspc_01\"]},\"openai\":{\"projects\":[\"proj_9xY\",\"proj_2\"]}}}]"' &&
  expect "bucket" up_has '"ParameterKey":"GatewayLogBucketArns","ParameterValue":"arn:aws:s3:::acme-litellm-logs"' &&
  expect "objects" up_has '"ParameterKey":"GatewayLogObjectArns","ParameterValue":"arn:aws:s3:::acme-litellm-logs/gateway-logs/*"' &&
  expect "prefix" up_has '"ParameterKey":"GatewayLogPrefixes","ParameterValue":"gateway-logs/*"' &&
  expect "everything else as it was" up_has '{"ParameterKey":"CodeBucket","UsePreviousValue":true}' &&
  up_has '{"ParameterKey":"CloudPiExternalId","UsePreviousValue":true}' &&
  expect "remembered" grep -q "^GW_SOURCE_litellm-prod=" "$AI_EXPORTER_STATE"
}

t_add_gateway_source_options() {
  install_ok && add_gw --openai-all --kms-key-arn arn:aws:kms:us-east-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab --no-person-ids default_user_id,svc-ci --type cloudpi_record
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "all" up_has '\"openai\":\"all\"' && expect "type" up_has '\"type\":\"cloudpi_record\"' &&
  expect "no-person ids" up_has '\"no_person_ids\":[\"default_user_id\",\"svc-ci\"]' &&
  expect "kms" up_has '"ParameterKey":"GatewayKmsKeyArns","ParameterValue":"arn:aws:kms:us-east-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab"'
}

t_bad_gateway_sources_are_refused_before_anything_changes() {
  install_ok
  local bad
  for bad in "--openai-projects p --prefix ''" "--openai-projects p --name Bad_Name" \
             "--openai-projects p --type kong" "--openai-projects p --bucket NOT_A_BUCKET" \
             "--openai-projects p --openai-keys k" "--openai-projects p --kms-key-arn my-key" \
             "--openai-projects 'a b'"; do
    eval "add_gw $bad"
    expect "refused: $bad ($OUT)" [ "$CODE" -ne 0 ] && expect "no stack update: $bad" ! log_has "update-stack" || return 1
  done
}

t_a_second_source_must_not_overlap_and_names_are_unique() {
  install_ok && add_gw --openai-projects proj_9xY
  run add-gateway-source --name kong-edge --type litellm --bucket other-logs --prefix ai --openai-projects proj_9xY,proj_3
  expect "overlap refused" [ "$CODE" -ne 0 ] && expect "says overlap" grep -q "overlap" <<< "$OUT" &&
  add_gw --openai-projects proj_other
  expect "duplicate name refused" [ "$CODE" -ne 0 ] && expect "points to set-gateway-source" grep -q "set-gateway-source" <<< "$OUT" &&
  run add-gateway-source --name kong-edge --type litellm --bucket other-logs --prefix ai --openai-projects proj_3
  expect "a separate project is fine ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "both sources" up_has 'litellm-prod' && up_has 'kong-edge' &&
  expect "both buckets" up_has '"ParameterValue":"arn:aws:s3:::acme-litellm-logs,arn:aws:s3:::other-logs"'
}

t_set_and_remove_a_gateway_source() {
  install_ok && add_gw --openai-projects proj_9xY
  run set-gateway-source --name litellm-prod --type litellm --bucket acme-litellm-logs --prefix gateway-logs --openai-projects proj_new
  expect "set ($OUT)" [ "$CODE" -eq 0 ] && expect "new scope" up_has 'proj_new' && expect "old scope gone" ! up_has 'proj_9xY' &&
  run remove-gateway-source --name litellm-prod
  expect "removed ($OUT)" [ "$CODE" -eq 0 ] && expect "no sources" up_has '"ParameterKey":"GatewaySources","ParameterValue":"[]"' &&
  expect "no read access left" up_has '"ParameterKey":"GatewayLogBucketArns","ParameterValue":""' &&
  expect "forgotten" ! grep -q "^GW_SOURCE_litellm-prod=" "$AI_EXPORTER_STATE" &&
  run remove-gateway-source --name litellm-prod
  expect "unknown source refused" [ "$CODE" -ne 0 ]
}

t_account_map_entries() {
  install_ok && add_gw --openai-projects proj_a,proj_b
  run add-account-map --source litellm-prod --provider openai --account proj_a --model-id openai-proj-a
  expect "added ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "map" up_has '"ParameterKey":"GatewayAccountMap","ParameterValue":"[{\"source\":\"litellm-prod\",\"provider\":\"openai\",\"account\":\"proj_a\",\"match\":{\"model_id\":\"openai-proj-a\"}}]"' &&
  run add-account-map --source unknown --provider openai --account proj_a --model-id x
  expect "unknown source refused" [ "$CODE" -ne 0 ] &&
  run add-account-map --source litellm-prod --provider openai --account proj_a
  expect "a match is required" [ "$CODE" -ne 0 ] &&
  run remove-gateway-source --name litellm-prod
  expect "its map goes with it" up_has '"ParameterKey":"GatewayAccountMap","ParameterValue":"[]"'
}

t_set_gateway_source_keeps_its_account_map() {  # found in the real-bill lab 2026-11-27
  install_ok && add_gw --openai-projects proj_a
  run add-account-map --source litellm-prod --provider openai --account proj_a --model-id openai-proj-a
  run set-gateway-source --name litellm-prod --type litellm --bucket acme-litellm-logs --prefix gateway-logs --openai-projects proj_a,proj_b
  expect "set ($OUT)" [ "$CODE" -eq 0 ] && expect "new scope" up_has 'proj_b' &&
  expect "the map is kept" up_has '"ParameterKey":"GatewayAccountMap","ParameterValue":"[{\"source\":\"litellm-prod\"' &&
  expect "still in the state" grep -q '^GW_MAP={"source":"litellm-prod"' "$AI_EXPORTER_STATE"
}

t_list_gateway_sources() {
  install_ok && add_gw --openai-projects proj_9xY
  run list-gateway-sources
  expect "exit 0" [ "$CODE" -eq 0 ] && expect "lists it" grep -q "litellm-prod" <<< "$OUT" && grep -q "acme-litellm-logs/gateway-logs" <<< "$OUT"
}

t_gateway_dry_run_changes_nothing() {
  install_ok && local before; before="$(cat "$AI_EXPORTER_STATE")"
  add_gw --openai-projects proj_9xY --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "shows the update" grep -q "(dry run) aws cloudformation update-stack" <<< "$OUT" &&
  expect "nothing called" ! log_has "update-stack" && expect "state untouched" [ "$(cat "$AI_EXPORTER_STATE")" = "$before" ]
}

t_a_release_without_gateway_support_is_refused() {
  install_ok && touch "$FAKE_AWS_DIR/no-gateway-params"
  add_gw --openai-projects proj_9xY
  expect "refused" [ "$CODE" -ne 0 ] && expect "says upgrade" grep -q "upgrade" <<< "$OUT" && expect "no update" ! log_has "update-stack"
}

t_no_change_to_the_stack_is_not_an_error() {
  install_ok && touch "$FAKE_AWS_DIR/no-updates"
  add_gw --openai-projects proj_9xY
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "says so" grep -q "already" <<< "$OUT"
}

t_reinstall_keeps_the_gateway_sources() {
  install_ok && add_gw --openai-projects proj_9xY && install_ok
  expect "still remembered" grep -q "^GW_SOURCE_litellm-prod=" "$AI_EXPORTER_STATE"
}

# ---------- Langfuse sources (spec 147, langfuse-plan 4.8 - 4.9) ----------

add_lf() { run add-gateway-source --name langfuse-prod --type langfuse --bucket acme-langfuse-export --prefix cloudpi-export/cmproj01 --openai-projects proj_9xY "$@"; }
LF_BLOCK='\"langfuse\":{\"connections\":{\"openai-acme\":\"openai\",\"anthropic-acme\":\"anthropic\"},\"agent_key\":\"bot\",\"slice_keys\":[\"owner\",\"env\"]}'

t_add_a_langfuse_source() {
  install_ok && add_lf --connection openai-acme=openai --connection anthropic-acme=anthropic --agent-key bot --slice-keys owner,env
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "type" up_has '\"type\":\"langfuse\",\"storage\":\"s3\",\"bucket\":\"acme-langfuse-export\",\"prefix\":\"cloudpi-export/cmproj01\"' &&
  expect "its own block" up_has "$LF_BLOCK" &&
  expect "read access on the export folder only" up_has '"ParameterKey":"GatewayLogObjectArns","ParameterValue":"arn:aws:s3:::acme-langfuse-export/cloudpi-export/cmproj01/*"' &&
  run list-gateway-sources
  expect "listed as langfuse" grep -q "langfuse-prod: langfuse logs at s3://acme-langfuse-export/cloudpi-export/cmproj01/" <<< "$OUT"
}

t_a_langfuse_source_with_only_its_connections() {
  install_ok && add_lf --connection openai-acme=openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "defaults left to the exporter" up_has '\"langfuse\":{\"connections\":{\"openai-acme\":\"openai\"}}}'
}

t_bad_langfuse_sources_are_refused_before_anything_changes() {
  install_ok
  local bad
  for bad in "" "--connection openai-acme" "--connection openai-acme=azure" "--connection 'my conn=openai'" \
             "--connection a=openai --connection a=anthropic" "--connection a=openai --agent-key 'a b'" \
             "--connection a=openai --slice-keys 'x y'"; do
    eval "add_lf $bad"
    expect "refused: $bad ($OUT)" [ "$CODE" -ne 0 ] && expect "no stack update: $bad" ! log_has "update-stack" || return 1
  done
  add_gw --openai-projects proj_9xY --connection openai-acme=openai
  expect "litellm takes no connections" [ "$CODE" -ne 0 ] && expect "says langfuse only" grep -q "langfuse only" <<< "$OUT"
}

t_langfuse_account_map_matches_on_the_connection() {
  install_ok && add_lf --connection openai-acme=openai && add_gw --openai-projects proj_other
  run add-account-map --source langfuse-prod --provider openai --account proj_9xY --connection openai-acme
  expect "added ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "map" up_has '{\"source\":\"langfuse-prod\",\"provider\":\"openai\",\"account\":\"proj_9xY\",\"match\":{\"connection\":\"openai-acme\"}}' &&
  run add-account-map --source langfuse-prod --provider openai --account proj_9xY --model-id x
  expect "litellm match refused for langfuse" [ "$CODE" -ne 0 ] && expect "says connection" grep -q -- "--connection" <<< "$OUT" &&
  run add-account-map --source litellm-prod --provider openai --account proj_other --connection openai-acme
  expect "connection refused for litellm" [ "$CODE" -ne 0 ]
}

t_a_source_with_an_account_map_keeps_its_type() {
  install_ok && add_gw --openai-projects proj_a
  run add-account-map --source litellm-prod --provider openai --account proj_a --model-id openai-proj-a
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name litellm-prod --type langfuse --bucket acme-litellm-logs --prefix gateway-logs --connection openai-acme=openai --openai-projects proj_a
  expect "type change refused" [ "$CODE" -ne 0 ] && expect "says remove and add" grep -q "remove it" <<< "$OUT"
}

t_a_langfuse_account_map_names_one_of_its_connections() {
  install_ok && add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_9xY --connection openai-other
  expect "unknown connection refused" [ "$CODE" -ne 0 ] && expect "says so" grep -q "not one of" <<< "$OUT" &&
  run add-account-map --source langfuse-prod --provider anthropic --account wrkspc_1 --connection openai-acme
  expect "wrong provider refused" [ "$CODE" -ne 0 ]
}

t_the_bucket_must_exist_already() {
  run install --release ai-exporter-1.0.0 --bucket no-such-bucket
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "it must exist already" <<< "$OUT" &&
  expect "no bucket created" ! log_has "create-bucket" && expect "nothing deployed" ! log_has "cloudformation deploy" &&
  run install --release ai-exporter-1.0.0 --bucket s3://acme-billing
  expect "a name, not a URL" [ "$CODE" -ne 0 ] && expect "says so" grep -q "without s3://" <<< "$OUT"
}

t_a_bucket_in_another_region_is_refused() {
  echo eu-west-1 > "$FAKE_AWS_DIR/bucket-location"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "names both regions" grep -q "is in eu-west-1, but the exporter is being installed in us-east-1" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy"
}

t_the_buckets_kms_key_is_found() {
  local key="arn:aws:kms:us-east-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab"
  printf 'aws:kms\t%s\n' "$key" > "$FAKE_AWS_DIR/bucket-encryption"
  install_ok; expect "by ARN ($OUT)" [ "$CODE" -eq 0 ] && expect "passed on" params_has "OutputKmsKeyArn=$key" &&
  printf 'aws:kms\t%s\n' "${key##*/}" > "$FAKE_AWS_DIR/bucket-encryption"
  install_ok; expect "by id ($OUT)" [ "$CODE" -eq 0 ] && expect "passed on" params_has "OutputKmsKeyArn=$key" &&
  printf 'aws:kms\tNone\n' > "$FAKE_AWS_DIR/bucket-encryption"
  install_ok; expect "AWS-managed key ($OUT)" [ "$CODE" -eq 0 ] && expect "needs nothing" ! params_has "OutputKmsKeyArn" &&
  printf 'aws:kms\talias/billing\n' > "$FAKE_AWS_DIR/bucket-encryption"
  install_ok; expect "alias warns ($OUT)" grep -q -- "--bucket-kms-key-arn" <<< "$OUT"
}

t_a_folder_with_files_in_it_is_a_warning() {
  install_ok; expect "warns" grep -q "already has files" <<< "$OUT" &&
  install_ok; expect "not when the stack is installed" ! grep -q "already has files" <<< "$OUT" &&
  rm -f "$FAKE_AWS_DIR/stack"; touch "$FAKE_AWS_DIR/no-files"
  install_ok; expect "not when the folder is empty" ! grep -q "already has files" <<< "$OUT"
}

t_your_own_bucket_is_never_deleted() {
  install_ok; : > "$FAKE_AWS_LOG"
  run uninstall --yes --delete-data
  expect "refused" [ "$CODE" -ne 0 ] && expect "says it is yours" grep -q "is your own" <<< "$OUT" &&
  expect "nothing deleted" ! grep -qE "s3 rm|delete-bucket|delete-stack" "$FAKE_AWS_LOG"
}

t_installing_again_over_an_older_stack_keeps_its_bucket_and_folders() {
  install_older
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no org id" ! params_has "OrgId" &&
  expect "its code bucket" params_has "CodeBucket=cloudpi-ai-exporter-code-123456789012-us-east-1" &&
  expect "still its own bucket" ! params_has "ExistingBucketName" &&
  run install --release ai-exporter-1.0.0 --bucket acme-billing
  expect "cannot be moved to another bucket" [ "$CODE" -ne 0 ] && expect "says so" grep -q "already writes to the bucket" <<< "$OUT"
}

t_reinstalling_the_same_stack_needs_no_bucket() {
  install_ok; : > "$FAKE_AWS_LOG"
  run install --release ai-exporter-1.0.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "deployed" log_has "cloudformation deploy"
}

t_a_release_that_would_create_a_bucket_is_refused() {
  local dir="$FAKE_RELEASE_DIR/ai-exporter-1.0.0"
  printf 'AWSTemplateFormatVersion: "2010-09-09"\n' > "$dir/ai-exporter-template.yaml"
  sed -i "s/\"template_sha256\": \"[^\"]*\"/\"template_sha256\": \"$(sha "$dir/ai-exporter-template.yaml")\"/" "$dir/ai-exporter-manifest.json"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says too old" grep -q "too old for this script" <<< "$OUT" && expect "nothing deployed" ! log_has "cloudformation deploy"
}

# ---------- a gateway from its log location only ----------

t_add_a_gateway_with_only_its_logs() {
  install_ok && run add-gateway-source --logs s3://acme-logs/gateway-logs/
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source" up_has '[{\"name\":\"litellm\",\"type\":\"litellm\",\"storage\":\"s3\",\"bucket\":\"acme-logs\",\"prefix\":\"gateway-logs\",\"scope\":{\"anthropic\":\"all\",\"openai\":\"all\"}}]' &&
  expect "says what it splits" grep -q "every bill line of: OpenAI Anthropic" <<< "$OUT" &&
  run add-gateway-source --logs s3://acme-logs/other
  expect "a second one needs a name" [ "$CODE" -ne 0 ] && expect "says so" grep -q -- "--name <another name>" <<< "$OUT" &&
  run add-gateway-source --logs s3://acme-logs/other --name second
  expect "and its own scope" [ "$CODE" -ne 0 ] && expect "says so" grep -q "give each its own scope" <<< "$OUT" &&
  run remove-gateway-source
  expect "the only one needs no name ($OUT)" [ "$CODE" -eq 0 ]
}

t_bad_log_locations_are_refused() {
  install_ok
  local bad
  for bad in acme-logs s3://acme-logs s3://acme-logs/ s3:///x; do
    run add-gateway-source --logs "$bad"
    expect "refused: $bad ($OUT)" [ "$CODE" -eq 2 ] && expect "no stack update" ! log_has "update-stack" || return 1
  done
  run add-gateway-source --logs s3://a-bucket/x --bucket b-bucket; expect "not both" [ "$CODE" -eq 2 ]
}

t_changing_where_the_logs_are_keeps_the_scope() {
  install_ok && add_gw --openai-projects proj_9xY
  run set-gateway-source --logs s3://new-logs/folder
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "new place" up_has '\"bucket\":\"new-logs\"' &&
  expect "same scope, not everything" up_has '\"scope\":{\"openai\":{\"projects\":[\"proj_9xY\"]}}'
}

t_langfuse_splits_only_the_providers_of_its_connections() {
  install_ok && run add-gateway-source --logs s3://acme-lf/export/proj --connection oai=openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "langfuse" up_has '\"type\":\"langfuse\"' && expect "openai only" up_has '\"scope\":{\"openai\":\"all\"}'
}

t_an_empty_log_folder_is_a_warning() {
  install_ok && touch "$FAKE_AWS_DIR/no-files" && run add-gateway-source --logs s3://acme-logs/typo
  expect "still added ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no log files seen at s3://acme-logs/typo/" <<< "$OUT"
}

t_no_alarm_email_is_a_clear_warning() {
  install_ok
  expect "exit 0" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no --alarm-email: a failed run raises the CloudWatch alarm, but nobody is told" <<< "$OUT" &&
  install_ok --alarm-email ops@example.com
  expect "no warning with an address" ! grep -q "nobody is told" <<< "$OUT"
}

t_a_langfuse_connection_moved_to_the_other_provider_loses_its_old_account_map_entry() {  # review 2026-12-04
  install_ok && add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_9xY --connection openai-acme
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name langfuse-prod --type langfuse --bucket acme-langfuse-export --prefix cloudpi-export/cmproj01 --openai-projects proj_9xY --connection openai-acme=anthropic --anthropic-all
  expect "set ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no longer lists that connection" <<< "$OUT" &&
  expect "entry gone" ! grep -q '"connection":"openai-acme"' "$AI_EXPORTER_STATE" &&
  expect "no message written into the state" ! grep -q "WARN\|no longer lists" "$AI_EXPORTER_STATE"
}

# ---------- review 2026-12-04 ----------

t_running_the_install_again_with_the_region_from_aws_configure() {
  unset AWS_REGION                                        # the region comes from `aws configure`
  install_ok
  expect "first install ($OUT)" [ "$CODE" -eq 0 ] && : > "$FAKE_AWS_LOG" &&
  install_ok
  expect "the same install again ($OUT)" [ "$CODE" -eq 0 ] && expect "not taken for another region" ! grep -q "already installed in region" <<< "$OUT" &&
  expect "deployed" log_has "cloudformation deploy"
}

t_projects_on_one_source_and_keys_on_another_are_refused() {
  install_ok && add_gw --openai-projects proj_1
  run add-gateway-source --name keys-gw --type litellm --bucket other-logs --prefix ai --openai-keys key_in_proj_1
  expect "refused" [ "$CODE" -ne 0 ] && expect "says same kind of scope" grep -q "same kind of scope" <<< "$OUT"
}

t_the_same_account_map_entry_twice_changes_nothing() {
  install_ok && add_gw --openai-projects proj_a
  run add-account-map --source litellm-prod --provider openai --account proj_a --model-id dep-a
  expect "added ($OUT)" [ "$CODE" -eq 0 ] && : > "$FAKE_AWS_LOG" &&
  run add-account-map --source litellm-prod --provider openai --account proj_a --model-id dep-a
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "says already there" grep -q "already there" <<< "$OUT" &&
  expect "no stack update" ! log_has "update-stack" && expect "one entry" [ "$(grep -c '^GW_MAP=' "$AI_EXPORTER_STATE")" -eq 1 ]
}

t_reinstalling_keeps_the_folder() {
  install_ok; echo "custom" > "$FAKE_AWS_DIR/prefix"
  run install --release ai-exporter-1.0.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "same folder" params_has "OutputPrefix=custom"
}

t_upgrading_an_older_release_says_the_folder_moves() {
  install_ok; make_release ai-exporter-1.1.0 1.1.0
  run upgrade ai-exporter-1.1.0
  expect "not from a new release" ! grep -q "Change the folder in CloudPi" <<< "$OUT" &&
  sed -i 's/^RELEASE=.*/RELEASE=ai-exporter-0.4.0/' "$AI_EXPORTER_STATE" && run upgrade ai-exporter-1.1.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "Change the folder in CloudPi to ai-billing, or its costs stop updating" <<< "$OUT" &&
  sed -i 's/^RELEASE=.*/RELEASE=ai-exporter-0.4.0/' "$AI_EXPORTER_STATE"
  install_ok; expect "a second install warns too" grep -q "Change the folder in CloudPi" <<< "$OUT"
}

t_an_unknown_org_id_option_is_refused() {
  run install --release ai-exporter-1.0.0 --org-id 44
  expect "refused" [ "$CODE" -ne 0 ] && expect "names it" grep -q -- "--org-id" <<< "$OUT"
}

# ---------- Amazon Bedrock (PRD 147 bedrock-design §5.8): the customer's own export, never created here ----------

bedrock_install() { install_ok --providers aws-bedrock --aws-bedrock-cur s3://acme-cur/exports/cloudpi-bedrock-cur "$@"; }
add_bedrock_cw() { run add-gateway-source --aws-bedrock-logs cloudwatch:/aws/bedrock/invocations --regions us-east-1,us-west-2 "$@"; }
make_old_release() { make_release ai-exporter-1.0.0 1.0.0 "zip bytes of 1.0.0" ""; }   # a template without Bedrock

t_bedrock_install_reads_the_customers_export() {
  unset ANTHROPIC_ADMIN_KEY OPENAI_ADMIN_KEY   # Bedrock needs no key
  bedrock_install --aws-bedrock-billing-account 111122223333
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "bedrock on" params_has "EnableAwsBedrock=true" && expect "others off" params_has "EnableAnthropic=false" &&
  params_has "EnableOpenAI=false" &&
  expect "export bucket" params_has "AwsBedrockBillBucket=acme-cur" &&
  expect "export path" params_has "AwsBedrockBillPrefix=exports/cloudpi-bedrock-cur" &&
  expect "a Bedrock-only export" params_has "AwsBedrockBillSource=export" &&
  expect "payer" params_has "AwsBedrockBillingAccount=111122223333" &&
  expect "looked for the export's files" log_has "--bucket acme-cur --prefix exports/cloudpi-bedrock-cur/metadata/" &&
  expect "no export created" ! log_has "bcm-data-exports" && expect "no bucket changed" ! grep -qE "s3api (create|put)-" "$FAKE_AWS_LOG" &&
  expect "remembered" grep -q "^BEDROCK_CUR=s3://acme-cur/exports/cloudpi-bedrock-cur$" "$AI_EXPORTER_STATE" &&
  expect "providers remembered" grep -q "^PROVIDERS=aws-bedrock$" "$AI_EXPORTER_STATE"
}

t_bedrock_next_to_the_other_providers() {
  install_ok --providers anthropic,openai,aws-bedrock --aws-bedrock-cur s3://acme-cur/exports/cloudpi-bedrock-cur
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "all on" params_has "EnableAnthropic=true" &&
  params_has "EnableOpenAI=true" && params_has "EnableAwsBedrock=true" &&
  expect "no payer given: any" params_has "AwsBedrockBillingAccount=\""
}

t_without_bedrock_it_is_off() {
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "bedrock off" params_has "EnableAwsBedrock=false" &&
  expect "no export" ! params_has "AwsBedrockBillBucket="
}

t_bedrock_needs_the_export_location() {
  unset ANTHROPIC_ADMIN_KEY OPENAI_ADMIN_KEY
  install_ok --providers aws-bedrock
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the flag" grep -q -- "--aws-bedrock-cur" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy"
}

t_bad_bedrock_options_are_refused() {
  local loc
  for loc in "acme-cur/exports/x" "s3://acme-cur" "s3://acme-cur/" "s3://Bad_Bucket/x" "s3://acme-cur/a b"; do
    install_ok --providers aws-bedrock --aws-bedrock-cur "$loc"
    expect "refused $loc" [ "$CODE" -ne 0 ] && expect "names the flag ($loc)" grep -q -- "--aws-bedrock-cur" <<< "$OUT" || return 1
  done
  bedrock_install --aws-bedrock-billing-account 1234
  expect "bad payer refused" [ "$CODE" -ne 0 ] && expect "names it" grep -q -- "--aws-bedrock-billing-account" <<< "$OUT" &&
  install_ok --aws-bedrock-cur s3://acme-cur/exports/cloudpi-bedrock-cur
  expect "export without bedrock refused" [ "$CODE" -ne 0 ] && expect "says to add it" grep -q -- "--providers" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy"
}

t_the_whole_cur_can_be_the_bedrock_bill() {
  bedrock_install --aws-bedrock-full-cur
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "full cur" params_has "AwsBedrockBillSource=full_cur"
}

t_an_export_not_delivered_yet_is_a_warning() {
  touch "$FAKE_AWS_DIR/no-files"
  bedrock_install
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no files of the export" <<< "$OUT"
}

t_a_release_without_bedrock_is_refused_for_bedrock_only() {
  make_old_release
  bedrock_install
  expect "refused" [ "$CODE" -ne 0 ] && expect "says too old" grep -q "too old for Bedrock" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy" &&
  install_ok
  expect "the others still install ($OUT)" [ "$CODE" -eq 0 ] && expect "no bedrock parameter" ! params_has "EnableAwsBedrock="
}

t_reinstalling_keeps_the_bedrock_export() {
  bedrock_install --aws-bedrock-billing-account 111122223333 && rm -f "$FAKE_AWS_DIR/deploy-params.json"
  install_ok --providers aws-bedrock
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "same export" params_has "AwsBedrockBillBucket=acme-cur" &&
  params_has "AwsBedrockBillPrefix=exports/cloudpi-bedrock-cur" && expect "same payer" params_has "AwsBedrockBillingAccount=111122223333"
}

t_add_bedrock_cloudwatch_logs() {
  bedrock_install && add_bedrock_cw
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source" up_has '"ParameterKey":"GatewaySources","ParameterValue":"[{\"name\":\"aws-bedrock\",\"type\":\"aws-bedrock\",\"scope\":{\"aws-bedrock\":\"all\"},\"aws-bedrock\":{\"reader\":\"cloudwatch\",\"log_group\":\"/aws/bedrock/invocations\",\"regions\":[\"us-east-1\",\"us-west-2\"]}}]"' &&
  expect "log groups" up_has '"ParameterKey":"AwsBedrockLogGroupArns","ParameterValue":"arn:aws:logs:us-east-1:123456789012:log-group:/aws/bedrock/invocations:*,arn:aws:logs:us-west-2:123456789012:log-group:/aws/bedrock/invocations:*"' &&
  expect "no log bucket" up_has '"ParameterKey":"GatewayLogBucketArns","ParameterValue":""' &&
  run list-gateway-sources
  expect "listed" grep -q "aws-bedrock: aws-bedrock logs in CloudWatch /aws/bedrock/invocations (us-east-1,us-west-2)" <<< "$OUT"
}

t_add_bedrock_s3_logs() {
  bedrock_install && run add-gateway-source --aws-bedrock-logs s3://acme-bedrock-logs/bedrock --regions us-east-1
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source" up_has '[{\"name\":\"aws-bedrock\",\"type\":\"aws-bedrock\",\"storage\":\"s3\",\"bucket\":\"acme-bedrock-logs\",\"prefix\":\"bedrock\",\"scope\":{\"aws-bedrock\":\"all\"},\"aws-bedrock\":{\"reader\":\"s3\",\"regions\":[\"us-east-1\"]}}]' &&
  expect "bucket read access" up_has '"ParameterKey":"GatewayLogBucketArns","ParameterValue":"arn:aws:s3:::acme-bedrock-logs"' &&
  expect "no log groups" up_has '"ParameterKey":"AwsBedrockLogGroupArns","ParameterValue":""'
}

t_bedrock_log_options() {
  bedrock_install && add_bedrock_cw --aws-bedrock-accounts 111122223333,444455556666 --slice-keys team,agent
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "accounts" up_has '\"scope\":{\"aws-bedrock\":{\"accounts\":[\"111122223333\",\"444455556666\"]}}' &&
  expect "split keys" up_has '\"split_keys\":[\"team\",\"agent\"]'
}

t_bad_bedrock_log_sources_are_refused_before_anything_changes() {
  bedrock_install
  run add-gateway-source --aws-bedrock-logs cloudwatch:/aws/bedrock/invocations
  expect "regions needed" [ "$CODE" -ne 0 ] && expect "names --regions" grep -q -- "--regions" <<< "$OUT" &&
  add_bedrock_cw --regions us-east-one
  expect "bad region" [ "$CODE" -ne 0 ] && grep -q -- "--regions" <<< "$OUT" &&
  run add-gateway-source --aws-bedrock-logs cloudwatch: --regions us-east-1
  expect "no log group" [ "$CODE" -ne 0 ] && grep -q -- "--aws-bedrock-logs" <<< "$OUT" &&
  run add-gateway-source --aws-bedrock-logs ftp://x/y
  expect "bad location" [ "$CODE" -ne 0 ] && grep -q -- "--aws-bedrock-logs" <<< "$OUT" &&
  add_bedrock_cw --type litellm
  expect "not litellm" [ "$CODE" -ne 0 ] && grep -q -- "--type" <<< "$OUT" &&
  add_bedrock_cw --openai-all
  expect "no openai scope" [ "$CODE" -ne 0 ] && grep -q "only split aws-bedrock" <<< "$OUT" &&
  add_bedrock_cw --aws-bedrock-accounts 12
  expect "bad account" [ "$CODE" -ne 0 ] && grep -q -- "--aws-bedrock-accounts" <<< "$OUT" &&
  run add-gateway-source --logs s3://acme-logs/gateway-logs --aws-bedrock-accounts 111122223333
  expect "accounts only for bedrock" [ "$CODE" -ne 0 ] && grep -q -- "--aws-bedrock-accounts" <<< "$OUT" &&
  expect "nothing updated" [ ! -f "$FAKE_AWS_DIR/update-params.json" ]
}

t_bedrock_logs_need_bedrock_installed() {
  install_ok && add_bedrock_cw
  expect "refused" [ "$CODE" -ne 0 ] && expect "says how" grep -q -- "--providers <yours>,aws-bedrock " <<< "$OUT" &&
  expect "nothing updated" [ ! -f "$FAKE_AWS_DIR/update-params.json" ]
}

t_two_bedrock_log_sources_must_not_overlap() {
  bedrock_install && add_bedrock_cw && run add-gateway-source --name bedrock-2 --aws-bedrock-logs s3://acme-bedrock-logs/bedrock
  expect "overlap refused" [ "$CODE" -ne 0 ] && expect "says overlap" grep -q "overlap" <<< "$OUT"
}

t_bedrock_logs_need_a_release_that_can_query_them() {
  bedrock_install && touch "$FAKE_AWS_DIR/no-bedrock-params" && add_bedrock_cw
  expect "refused" [ "$CODE" -ne 0 ] && expect "says upgrade" grep -q "upgrade" <<< "$OUT"
}

t_remove_a_bedrock_log_source() {
  bedrock_install && add_bedrock_cw && run remove-gateway-source
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no sources" up_has '"ParameterKey":"GatewaySources","ParameterValue":"[]"' &&
  expect "query access removed" up_has '"ParameterKey":"AwsBedrockLogGroupArns","ParameterValue":""'
}

t_bedrock_needs_no_account_map() {
  bedrock_install && add_bedrock_cw && run add-account-map --source aws-bedrock --provider aws-bedrock --account 111122223333 --model-id x
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "needs no account map" <<< "$OUT"
}

# ---------- review 2026-12-17: Bedrock sources ----------

t_setting_a_bedrock_source_keeps_its_scope_keys_and_regions() {
  bedrock_install && run add-gateway-source --name br-a --aws-bedrock-logs cloudwatch:/aws/bedrock/invocations \
    --regions us-east-1 --aws-bedrock-accounts 111122223333 --slice-keys team
  run set-gateway-source --name br-a --aws-bedrock-logs cloudwatch:/aws/bedrock/invocations --regions us-east-1,us-west-2
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "scope kept" up_has '\"scope\":{\"aws-bedrock\":{\"accounts\":[\"111122223333\"]}}' &&
  expect "keys kept" up_has '\"split_keys\":[\"team\"]' &&
  expect "regions changed" up_has '\"regions\":[\"us-east-1\",\"us-west-2\"]' &&
  run set-gateway-source --name br-a --slice-keys team,agent
  expect "set without the location ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "location kept" up_has '\"log_group\":\"/aws/bedrock/invocations\"' &&
  expect "regions kept" up_has '\"regions\":[\"us-east-1\",\"us-west-2\"]' &&
  expect "scope still kept" up_has '\"scope\":{\"aws-bedrock\":{\"accounts\":[\"111122223333\"]}}' &&
  expect "new keys" up_has '\"split_keys\":[\"team\",\"agent\"]'
}

t_setting_bedrock_logs_never_replaces_another_kind_of_source() {
  install_ok --providers anthropic,openai,aws-bedrock --aws-bedrock-cur s3://acme-cur/exports/cloudpi-bedrock-cur &&
  run add-gateway-source --logs s3://acme-logs/gateway-logs/
  local before; before="$(cat "$FAKE_AWS_DIR/update-params.json")"
  run set-gateway-source --aws-bedrock-logs cloudwatch:/aws/bedrock/invocations --regions us-east-1
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "not a Bedrock source" <<< "$OUT" &&
  expect "nothing updated" [ "$(cat "$FAKE_AWS_DIR/update-params.json")" = "$before" ] &&
  expect "litellm kept" grep -q '^GW_SOURCE_litellm=' "$AI_EXPORTER_STATE"
}

t_no_account_map_for_a_bedrock_source_of_any_provider() {
  install_ok --providers anthropic,openai,aws-bedrock --aws-bedrock-cur s3://acme-cur/exports/cloudpi-bedrock-cur &&
  add_bedrock_cw && run add-account-map --source aws-bedrock --provider openai --account proj_1 --model-id x
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "needs no account map" <<< "$OUT" &&
  expect "no map saved" ! grep -q '^GW_MAP=' "$AI_EXPORTER_STATE"
}

t_bedrock_split_keys_are_never_request_trace_or_session_ids() {
  bedrock_install
  local k
  for k in run_id trace_id session_id request_id span_id call_id litellm_call_id Run_ID; do
    add_bedrock_cw --slice-keys "agent,$k"
    expect "refused $k" [ "$CODE" -ne 0 ] && expect "names the flag ($k)" grep -q -- "--slice-keys" <<< "$OUT" || return 1
  done
  expect "nothing updated" [ ! -f "$FAKE_AWS_DIR/update-params.json" ]
}

t_the_type_of_a_bedrock_source_is_aws_bedrock() {
  bedrock_install && add_bedrock_cw --type aws-bedrock
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name aws-bedrock --type aws-bedrock --slice-keys team
  expect "set with its type ($OUT)" [ "$CODE" -eq 0 ]
}

t_upgrading_a_bedrock_install_to_a_release_without_bedrock_is_refused() {
  bedrock_install && make_release ai-exporter-0.9.0 0.9.0 "zip bytes of 0.9.0" "" && rm -f "$FAKE_AWS_LOG"
  run upgrade ai-exporter-0.9.0
  expect "refused" [ "$CODE" -ne 0 ] && expect "says too old" grep -q "too old for Bedrock" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "cloudformation deploy"
}

t_bedrock_s3_logs_need_a_release_with_bedrock() {
  bedrock_install && touch "$FAKE_AWS_DIR/no-bedrock-params"
  run add-gateway-source --aws-bedrock-logs s3://acme-bedrock-logs/bedrock
  expect "refused" [ "$CODE" -ne 0 ] && expect "says upgrade" grep -q "upgrade it first" <<< "$OUT" &&
  expect "nothing updated" [ ! -f "$FAKE_AWS_DIR/update-params.json" ]
}

t_messages_name_the_aws_bedrock_provider() {
  install_ok && add_bedrock_cw
  expect "install hint" grep -q -- "--providers <yours>,aws-bedrock " <<< "$OUT" &&
  install_ok --aws-bedrock-cur s3://acme-cur/exports/x
  expect "add hint" grep -q "add aws-bedrock to --providers" <<< "$OUT" &&
  run --help
  expect "help has no bare bedrock provider" ! grep -qE "with bedrock:|,bedrock( |$)" <<< "$OUT" &&
  expect "full-cur aligned" grep -qE "^  --aws-bedrock-full-cur +with aws-bedrock:" <<< "$OUT"
}

TESTS="${TESTS:-$(declare -F | awk '{print $3}' | grep '^t_')}"   # TESTS="t_one t_two" runs only those
for t in $TESTS; do
  if ( setup_env; "$t" ); then PASS=$((PASS + 1)); echo "ok   $t"; else FAIL=$((FAIL + 1)); FAILED+=("$t"); echo "FAIL $t"; fi
done
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
