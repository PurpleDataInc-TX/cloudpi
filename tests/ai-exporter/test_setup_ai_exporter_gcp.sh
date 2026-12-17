#!/usr/bin/env bash
# =============================================================================
# Tests for setup-ai-exporter-gcp.sh. They run the real script against a fake `gcloud` and `curl` (tests/ai-exporter/
# fakebin), so nothing real is downloaded or changed. Run:  bash tests/ai-exporter/test_setup_ai_exporter_gcp.sh
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../setup-ai-exporter-gcp.sh"
ANT_KEY="sk-ant-admin01-test-only-not-a-real-key"
OAI_KEY="sk-admin-test-only-not-a-real-key"
BUCKET="acme-billing-files"                         # the customer's own, existing bucket
OLD_BUCKET="cloudpi-ai-exporter-focus-acme-billing"  # one an older release created
BUILD_SA="cloudpi-ai-exporter-build@acme-billing.iam.gserviceaccount.com"
JOB_SA="cloudpi-ai-exporter-job@acme-billing.iam.gserviceaccount.com"
SCHED_SA="cloudpi-ai-exporter-sched@acme-billing.iam.gserviceaccount.com"
PASS=0 FAIL=0 FAILED=()

sha() { sha256sum "$1" | cut -d' ' -f1; }

make_release() {  # make_release <tag> <version> [gcp: yes|no|no-dockerfile]
  local dir="$FAKE_RELEASE_DIR/$1" pkg="ai-exporter-gcp-$2.tar.gz" src
  mkdir -p "$dir"
  src="$(mktemp -d)"
  [ "${3:-yes}" = "no-dockerfile" ] || printf 'FROM python:3.12-slim\n# version %s\n' "$2" > "$src/Dockerfile"
  printf 'wheel of %s' "$2" > "$src/cloudpi_deploy_ai-$2-py3-none-any.whl"
  printf 'httpx==0.28.1\n' > "$src/constraints.txt"
  tar -czf "$dir/$pkg" -C "$src" .
  rm -rf "$src"
  if [ "${3:-yes}" = "no" ]; then
    printf '{"tag": "%s", "version": "%s"}\n' "$1" "$2" > "$dir/ai-exporter-manifest.json"
  else
    printf '{"tag": "%s", "version": "%s", "gcp_source_file": "%s", "gcp_source_sha256": "%s"}\n' \
      "$1" "$2" "$pkg" "$(sha "$dir/$pkg")" > "$dir/ai-exporter-manifest.json"
  fi
}

setup_env() {
  T="$(mktemp -d)"
  export FAKE_GCLOUD_LOG="$T/gcloud.log" FAKE_GCLOUD_DIR="$T/gcloud" FAKE_RELEASE_DIR="$T/releases" AI_EXPORTER_BUILD_RETRY_WAIT=0
  export FAKE_AWS_LOG="$T/curl.log"   # the shared fake curl logs its calls there
  export AI_EXPORTER_RELEASE_BASE="https://example.invalid/releases/download" AI_EXPORTER_DIR="$T/work"
  export AI_EXPORTER_MONITORING_API="https://monitoring.example.invalid/v3"
  export AI_EXPORTER_STATE_DIR="$T" PATH="$HERE/fakebin:$PATH"
  export ANTHROPIC_ADMIN_KEY="$ANT_KEY" OPENAI_ADMIN_KEY="$OAI_KEY"
  export AI_EXPORTER_IAM_RETRIES=4 AI_EXPORTER_IAM_RETRY_SECONDS=0
  export TMPDIR="$T/tmp"  # so the temp-key check below looks where the script really writes
  mkdir -p "$FAKE_GCLOUD_DIR" "$TMPDIR" && : > "$FAKE_GCLOUD_LOG"
  make_release ai-exporter-1.0.0 1.0.0
  STATE="$T/.cloudpi-ai-exporter-gcp.cloudpi-ai-exporter.state"
  PARAMS="$T/.cloudpi-ai-exporter-gcp.cloudpi-ai-exporter.params.state"
  D="$FAKE_GCLOUD_DIR"
  touch "$D/bucket-$BUCKET"
}

run() { OUT="$("$SCRIPT" "$@" < /dev/null 2>&1)"; CODE=$?; }
install_ok() { run install --release ai-exporter-1.0.0 --bucket "$BUCKET" --region us-central1 "$@"; }
log_has() { grep -qF -- "$1" "$FAKE_GCLOUD_LOG"; }
env_has() { [ -f "$D/deployed-env.yaml" ] && grep -qF -- "$1" "$D/deployed-env.yaml"; }
expect() {  # expect <what> [!] <command...>: a leading ! means the command must fail
  local what="$1" negate=false ok=false; shift
  if [ "${1:-}" = "!" ]; then negate=true; shift; fi
  if "$@"; then ok=true; fi
  if [ "$ok" != "$negate" ]; then return 0; fi
  echo "    expected: $what"; exit 1  # ends this test (each runs in its own subshell), even mid-chain
}
every_call_names_the_project() {  # gcloud calls other than the account / project lookups carry --project
  ! grep -v '^gcloud auth \|^gcloud config ' "$FAKE_GCLOUD_LOG" | grep -vqF -- "--project acme-billing"
}

# ---- usage and checks before anything happens ----

t_help() { run --help; expect "exit 0" [ "$CODE" -eq 0 ] && expect "usage" grep -q "install" <<< "$OUT"; }

t_unknown_command() { run explode; expect "exit 2" [ "$CODE" -eq 2 ]; }

t_install_needs_release_region_and_bucket() {
  run install --bucket "$BUCKET" --region us-central1; expect "names --release" grep -q -- "--release" <<< "$OUT" &&
  run install --release ai-exporter-1.0.0 --bucket "$BUCKET"; expect "names --region" grep -q -- "--region" <<< "$OUT" &&
  expect "gcloud never called" [ ! -s "$FAKE_GCLOUD_LOG" ] &&
  run install --release ai-exporter-1.0.0 --region us-central1; expect "names --bucket" grep -q -- "--bucket" <<< "$OUT" &&
  expect "nothing changed" ! log_has "services enable"
}

t_bad_values_refused_before_any_gcloud_call() {
  install_ok --schedule "cron(0 6 * * ? *)"; expect "aws-style schedule refused" [ "$CODE" -eq 2 ] &&
  install_ok --schedule "0 0 6 * * *"; expect "azure-style schedule refused" [ "$CODE" -eq 2 ] &&
  install_ok --cloudpi-service-account "not-an-email"; expect "bad service account refused" [ "$CODE" -eq 2 ] &&
  run install --release ai-exporter-1.0.0 --bucket "$BUCKET" --region us-central1 --stack "Has_Capitals"
  expect "bad stack refused" [ "$CODE" -eq 2 ] &&
  run install --release ai-exporter-1.0.0 --bucket "$BUCKET" --region us-central1 --stack "a-stack-name-far-too-long-for-gcp"
  expect "long stack refused (service account ids are at most 30)" [ "$CODE" -eq 2 ] &&
  expect "gcloud never called" [ ! -s "$FAKE_GCLOUD_LOG" ]
}

t_signed_out_gcloud_refused() {
  touch "$D/signed-out"; install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says gcloud auth login" grep -q "gcloud auth login" <<< "$OUT"
}

t_a_token_sign_in_without_a_stored_credential_is_accepted() {   # an access token file, workload identity
  touch "$D/token-only"; install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "names the configured account" grep -q "working as ci-deployer@acme-billing.iam.gserviceaccount.com" <<< "$OUT" &&
  expect "the token is never shown" ! grep -q "ya29" <<< "$OUT"
}

t_no_project_is_a_clear_error() {
  touch "$D/no-project"; install_ok
  expect "refused" [ "$CODE" -eq 2 ] && expect "names --project" grep -q -- "--project <id>" <<< "$OUT"
}

t_a_project_without_access_is_refused() {
  touch "$D/no-access"; install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says so" grep -q "is not available to installer@acme.example" <<< "$OUT"
}

# ---- the release ----

t_damaged_package_refused() {
  printf 'tampered' > "$FAKE_RELEASE_DIR/ai-exporter-1.0.0/ai-exporter-gcp-1.0.0.tar.gz"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says damaged" grep -q "GCP package is damaged" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "run jobs deploy" && expect "no API enabled" ! log_has "services enable"
}

t_release_without_gcp_edition_refused() {
  make_release ai-exporter-1.2.0 1.2.0 no
  run install --release ai-exporter-1.2.0 --bucket "$BUCKET" --region us-central1
  expect "refused" [ "$CODE" -ne 0 ] && expect "says no GCP edition" grep -q "has no GCP edition" <<< "$OUT"
}

t_a_package_without_a_dockerfile_is_refused() {
  make_release ai-exporter-0.9.0 0.9.0 no-dockerfile
  run install --release ai-exporter-0.9.0 --bucket "$BUCKET" --region us-central1
  expect "refused" [ "$CODE" -ne 0 ] && expect "says no Dockerfile" grep -q "has no Dockerfile" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "run jobs deploy"
}

t_pinned_sha_mismatch_refused() {
  install_ok --expect-sha256 "$(printf '%064d' 0)"
  expect "refused" [ "$CODE" -ne 0 ] && expect "names the pin" grep -q -- "--expect-sha256" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "run jobs deploy"
}

# ---- install ----

t_install_creates_everything_stores_keys_and_deploys_the_job() {
  install_ok --backfill-months 3 --cloudpi-service-account cloudpi-reader@cloudpi-prod.iam.gserviceaccount.com
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "APIs enabled" log_has "services enable run.googleapis.com cloudbuild.googleapis.com" &&
  expect "job service account" [ -f "$D/sa-$JOB_SA" ] && expect "scheduler service account" [ -f "$D/sa-$SCHED_SA" ] &&
  expect "no bucket created or changed" ! grep -qE "storage buckets (create|update)" "$FAKE_GCLOUD_LOG" &&
  expect "job writes the bucket" grep -qF "serviceAccount:$JOB_SA roles/storage.objectUser" "$D/bucket-iam" &&
  expect "cloudpi only reads it" grep -qF "serviceAccount:cloudpi-reader@cloudpi-prod.iam.gserviceaccount.com roles/storage.objectViewer" "$D/bucket-iam" &&
  expect "secrets readable by the job only" grep -qF "cloudpi-ai-exporter-anthropic-admin-key serviceAccount:$JOB_SA roles/secretmanager.secretAccessor" "$D/secret-iam" &&
  grep -qF "cloudpi-ai-exporter-openai-admin-key serviceAccount:$JOB_SA roles/secretmanager.secretAccessor" "$D/secret-iam" &&
  expect "anthropic key stored" [ "$(cat "$D/value-cloudpi-ai-exporter-anthropic-admin-key")" = "$ANT_KEY" ] &&
  expect "openai key stored" [ "$(cat "$D/value-cloudpi-ai-exporter-openai-admin-key")" = "$OAI_KEY" ] &&
  expect "deployed from the release source" grep -qx "Dockerfile" "$D/deployed-source" &&
  expect "built as the stack's own build account" log_has "builds submit" && log_has "--service-account projects/acme-billing/serviceAccounts/$BUILD_SA" &&
  expect "charged to the install's project" log_has "--region us-central1 --billing-project acme-billing" &&
  expect "which may only build" grep -qxF "serviceAccount:$BUILD_SA roles/cloudbuild.builds.builder" "$D/project-iam" &&
  expect "image repository created" log_has "artifacts repositories create cloud-run-source-deploy --repository-format docker --location us-central1" &&
  expect "the job runs the built image" [ "$(cat "$D/deployed-image")" = "$(cat "$D/built-image")" ] &&
  grep -q "^us-central1-docker.pkg.dev/acme-billing/cloud-run-source-deploy/cloudpi-ai-exporter:" "$D/built-image" &&
  expect "job settings" log_has "run jobs deploy cloudpi-ai-exporter --image" && log_has "--service-account $JOB_SA" &&
  log_has "--max-retries 0 --task-timeout 4h" &&
  expect "config for the job" ! env_has '"org_id"' && env_has '"backfill_months": 3' &&
  env_has '"secret_name": "cloudpi-ai-exporter-anthropic-admin-key"' && env_has "OUTPUT_BUCKET: '$BUCKET'" && env_has "GCP_PROJECT: 'acme-billing'" &&
  expect "keys stored before the job is deployed" [ "$(grep -n 'secrets versions add' "$FAKE_GCLOUD_LOG" | tail -1 | cut -d: -f1)" -lt "$(grep -n 'run jobs deploy' "$FAKE_GCLOUD_LOG" | cut -d: -f1)" ] &&
  expect "scheduler may start the job" grep -qF "serviceAccount:$SCHED_SA roles/run.invoker" "$D/job-iam" &&
  expect "daily schedule" grep -qF -- "--schedule 0 6 * * * --time-zone UTC --uri https://run.googleapis.com/v2/projects/acme-billing/locations/us-central1/jobs/cloudpi-ai-exporter:run" "$D/schedule" &&
  expect "scheduler signs in as its account" grep -qF -- "--oauth-service-account-email $SCHED_SA" "$D/schedule" &&
  expect "alert on failed executions" grep -q 'metric.labels.result = \\"failed\\"' "$D/monitoring-alertPolicies.json" &&
  expect "every call names the project" every_call_names_the_project &&
  expect "state written" grep -q "ALERT_POLICY=projects/acme-billing/alertPolicies/222" "$STATE" &&
  expect "settings kept for upgrades" [ -f "$PARAMS" ]
}

t_the_alert_mails_only_when_an_address_is_given() {
  install_ok --alarm-email ops@example.com
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "an e-mail channel" grep -q '"email_address": "ops@example.com"' "$D/monitoring-notificationChannels.json" &&
  expect "the alert uses it" grep -q '"notificationChannels": \["projects/acme-billing/notificationChannels/111"\]' "$D/monitoring-alertPolicies.json" &&
  expect "no warning" ! grep -q "nobody is told" <<< "$OUT"
}

t_no_alarm_email_is_a_clear_warning_and_an_alert_without_channel() {
  install_ok
  expect "warns" grep -q "no --alarm-email: a failed run raises the alert, but nobody is told" <<< "$OUT" &&
  expect "no channel" [ ! -f "$D/monitoring-notificationChannels.json" ] &&
  expect "an alert anyway" grep -q '"notificationChannels": \[\]' "$D/monitoring-alertPolicies.json"
}

t_the_access_token_never_appears_on_a_command_line() {
  install_ok --alarm-email ops@example.com
  expect "exit 0" [ "$CODE" -eq 0 ] &&
  expect "token sent in a header file" grep -q "header-file=ai-exporter-auth" "$D/monitoring.log" &&
  expect "the file held it" grep -q "Authorization: Bearer ya29.fake-token-not-real" "$D/last-auth-header" &&
  expect "not on the curl command line" ! grep -qF "ya29.fake-token-not-real" "$FAKE_AWS_LOG" &&
  expect "not in the output" ! grep -qF "ya29.fake-token-not-real" <<< "$OUT"
}

t_one_provider_only() {
  unset ANTHROPIC_ADMIN_KEY
  install_ok --providers openai --requester-mode hashed
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "anthropic off" env_has '"anthropic": {"enabled": false, "secret_name": ""}' && env_has '"requester_mode": "hashed"' &&
  expect "no anthropic secret" [ ! -f "$D/secret-cloudpi-ai-exporter-anthropic-admin-key" ] && [ -f "$D/value-cloudpi-ai-exporter-openai-admin-key" ]
}

t_the_bucket_must_exist_already() {
  run install --release ai-exporter-1.0.0 --region us-central1 --bucket no-such-bucket
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "it must exist already" <<< "$OUT" &&
  expect "nothing created" ! grep -qE "buckets create|services enable|run jobs deploy" "$FAKE_GCLOUD_LOG" &&
  run install --release ai-exporter-1.0.0 --region us-central1 --bucket "gs://$BUCKET"
  expect "a name, not a URL" [ "$CODE" -eq 2 ] && expect "says so" grep -q "without gs://" <<< "$OUT"
}

t_the_job_may_use_only_its_own_folder_of_your_bucket() {
  install_ok --cloudpi-service-account cloudpi-reader@cloudpi-prod.iam.gserviceaccount.com
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "limited to the folder" python -c "
import json, sys
c = json.load(open(sys.argv[1]))['expression']
assert c == 'resource.name == \"projects/_/buckets/$BUCKET\" || resource.name.startsWith(\"projects/_/buckets/$BUCKET/objects/ai-billing/\")', c" "$D/condition.json" &&
  expect "every grant on it is limited" [ "$(grep -c "buckets add-iam-policy-binding gs://$BUCKET.*--condition-from-file" "$FAKE_GCLOUD_LOG")" -eq 2 ] &&
  expect "says what to enter in CloudPi" grep -q "bucket $BUCKET, folder ai-billing" <<< "$OUT" && expect "no org folder" ! grep -q "org=" <<< "$OUT"
}

t_a_bucket_without_uniform_access_is_refused() {
  touch "$D/not-uniform"; install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says why" grep -q "uniform bucket-level access" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "run jobs deploy" && expect "not changed" ! log_has "buckets update"
}

t_a_folder_with_files_in_it_is_a_warning() {
  install_ok; expect "warns" grep -q "already has files" <<< "$OUT" &&
  install_ok; expect "not when the stack is installed" ! grep -q "already has files" <<< "$OUT"
}

older_install() {  # what an install by an older release leaves: its own labelled bucket, an org id, no BUCKET_KIND
  install_ok
  sed -i -e "s/^OUTPUT_BUCKET=.*/OUTPUT_BUCKET=$OLD_BUCKET/" -e 's/^RELEASE=.*/&\nORG_ID=44/' -e '/^BUCKET_KIND=/d' "$STATE"
  echo "cloudpi-ai-exporter" > "$D/bucket-$OLD_BUCKET"; : > "$FAKE_GCLOUD_LOG"
}

t_installing_again_over_an_older_stack_keeps_its_bucket_and_folders() {
  older_install
  run install --release ai-exporter-1.0.0 --region us-central1
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "its bucket and org" env_has "OUTPUT_BUCKET: '$OLD_BUCKET'" && env_has '"org_id": "44"' &&
  expect "its run logs still expire" log_has "storage buckets update gs://$OLD_BUCKET --lifecycle-file" &&
  install_ok
  expect "cannot be moved to another bucket" [ "$CODE" -ne 0 ] && expect "says so" grep -q "already writes to the bucket" <<< "$OUT"
}

t_your_own_bucket_is_never_deleted() {
  install_ok; echo "cloudpi-ai-exporter" > "$D/bucket-$BUCKET"   # even with a label that looks like ours
  run upgrade ai-exporter-1.0.0; : > "$FAKE_GCLOUD_LOG"
  run uninstall --yes --delete-data
  expect "refused" [ "$CODE" -ne 0 ] && expect "says it is yours" grep -q "is your own" <<< "$OUT" &&
  expect "nothing deleted" ! grep -qE "storage rm|jobs delete|secrets delete" "$FAKE_GCLOUD_LOG"
}

t_reinstalling_the_same_stack_updates_in_place() {
  install_ok; : > "$FAKE_GCLOUD_LOG"
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "bucket not created again" ! log_has "storage buckets create" &&
  expect "schedule updated, not created" log_has "scheduler jobs update http" && ! log_has "scheduler jobs create" &&
  expect "alert not created again" [ "$(grep -c 'POST alertPolicies' "$D/monitoring.log")" -eq 1 ]
}

t_a_failed_deploy_stops_with_where_to_look() {
  touch "$D/deploy-fails"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "says where to look" grep -q "see Cloud Build's history" <<< "$OUT" &&
  expect "no schedule" [ ! -f "$D/schedule" ] && expect "no state" [ ! -f "$STATE" ]
}

t_no_billing_is_named_when_apis_cannot_be_enabled() {
  touch "$D/no-billing"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "mentions billing" grep -q "is billing turned on for acme-billing" <<< "$OUT"
}

t_keys_never_appear_in_output_logs_or_state() {
  install_ok
  expect "exit 0" [ "$CODE" -eq 0 ] &&
  expect "not in output" ! grep -qF "$ANT_KEY" <<< "$OUT" && expect "not in output" ! grep -qF "$OAI_KEY" <<< "$OUT" &&
  expect "not on any gcloud command line" ! log_has "$ANT_KEY" && expect "not on any gcloud command line" ! log_has "$OAI_KEY" &&
  expect "not in the state" ! grep -qF "sk-" "$STATE" && expect "not in the job settings" ! grep -qF "sk-" "$PARAMS" &&
  expect "not in the deployed environment" ! grep -qF "sk-" "$D/deployed-env.yaml" &&
  expect "temp key file removed" [ ! -e "$(cat "$D/last-key-path")" ] &&
  expect "no work folder left" [ -z "$(ls -A "$TMPDIR")" ]
}

t_dry_run_changes_nothing() {
  run install --release ai-exporter-1.0.0 --bucket "$BUCKET" --region us-central1 --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "says dry run" grep -q "dry run finished" <<< "$OUT" &&
  expect "shows the settings" grep -q "(dry run)   env OUTPUT_BUCKET: '$BUCKET'" <<< "$OUT" &&
  expect "nothing created" ! log_has "storage buckets create" && ! log_has "iam service-accounts create" &&
  expect "no key stored" ! log_has "secrets versions add" && expect "no job" [ ! -f "$D/job" ] &&
  expect "no alert" [ ! -f "$D/monitoring.log" ] && expect "no state" [ ! -f "$STATE" ] &&
  expect "no key in the output" ! grep -qF "$OAI_KEY" <<< "$OUT"
}

# ---- review of the GCP edition ----

t_a_new_service_account_that_iam_does_not_see_yet_is_waited_for() {
  echo 2 > "$D/iam-not-yet"
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "waited" grep -q "waiting for the new service account to reach IAM" <<< "$OUT" &&
  expect "granted in the end" grep -qF "serviceAccount:$JOB_SA roles/secretmanager.secretAccessor" "$D/secret-iam"
}

t_another_iam_error_stops_at_once_with_its_text() {
  touch "$D/iam-denied"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "names what failed" grep -q "could not let the job" <<< "$OUT" &&
  expect "shows gcloud's error" grep -q "PERMISSION_DENIED" <<< "$OUT" && expect "did not wait" ! grep -q "waiting for the new" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "run jobs deploy"
}

t_monitoring_calls_name_the_project_as_quota_project() {
  install_ok
  expect "exit 0" [ "$CODE" -eq 0 ] && expect "quota project" [ "$(cat "$D/quota-project")" = "acme-billing" ]
}

t_a_refused_monitoring_call_shows_googles_answer_and_never_the_token() {
  touch "$D/monitoring-fails"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "says what" grep -q "could not create the failed-run alert" <<< "$OUT" &&
  expect "with Google's reason" grep -q "Cloud Monitoring API has not been used in project acme-billing" <<< "$OUT" &&
  expect "no token" ! grep -qF "ya29.fake-token-not-real" <<< "$OUT"
}

t_a_failed_deploy_names_the_build_account_and_its_role() {
  touch "$D/deploy-fails"
  install_ok
  expect "fails" [ "$CODE" -ne 0 ] && expect "names the account" grep -qF "$BUILD_SA" <<< "$OUT" &&
  expect "names the role" grep -q "roles/cloudbuild.builds.builder" <<< "$OUT" &&
  expect "nothing deployed" ! log_has "run jobs deploy"
}

t_a_failed_install_can_be_run_again() {   # live test 2026-12-02: the bucket was made, the build failed
  touch "$D/deploy-fails"; install_ok
  expect "first install failed" [ "$CODE" -ne 0 ] && expect "no state" [ ! -f "$STATE" ] &&
  rm -f "$D/deploy-fails" && install_ok
  expect "the same install again works ($OUT)" [ "$CODE" -eq 0 ]
}

t_a_project_without_default_service_accounts_still_builds() {   # live test 2026-12-02
  install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no --source deploy" ! log_has "run jobs deploy cloudpi-ai-exporter --source" &&
  expect "no default account named" ! grep -q "compute@developer.gserviceaccount.com" "$FAKE_GCLOUD_LOG"
}

t_a_second_install_reuses_the_image_repository() {
  install_ok; : > "$FAKE_GCLOUD_LOG"; install_ok
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "not created again" ! log_has "artifacts repositories create"
}

# ---- day to day ----

t_set_key_adds_a_new_version_of_only_that_secret() {
  install_ok; rm -f "$D"/value-*; : > "$FAKE_GCLOUD_LOG"
  OPENAI_ADMIN_KEY="sk-admin-rotated-test-only" run set-key openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "rotated" [ "$(cat "$D/value-cloudpi-ai-exporter-openai-admin-key")" = "sk-admin-rotated-test-only" ] &&
  expect "anthropic untouched" [ ! -f "$D/value-cloudpi-ai-exporter-anthropic-admin-key" ] && expect "no redeploy" ! log_has "run jobs deploy"
}

t_run_now_executes_the_job_without_arguments() {
  install_ok; : > "$FAKE_GCLOUD_LOG"
  run run-now
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "executed" [ -f "$D/executed" ] &&
  expect "today's plan, as the schedule starts it" log_has "run jobs execute cloudpi-ai-exporter --region us-central1 --async --project acme-billing"
}

t_status_shows_executions_and_every_log_of_the_last_run() {
  install_ok
  run status
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "executions" grep -q "cloudpi-ai-exporter-abc12" <<< "$OUT" &&
  expect "the newest run" grep -q "last run: gs://$BUCKET/ai-billing/_runs/20261122T060012Z-3f9a1c2e" <<< "$OUT" &&
  expect "failed log shown" grep -q '"status": "failed", "provider": "anthropic"' <<< "$OUT" &&
  expect "ok log shown" grep -q '"status": "ok", "provider": "openai"' <<< "$OUT"
}

t_status_before_any_run() {
  install_ok; touch "$D/no-runs"
  run status
  expect "exit 0" [ "$CODE" -eq 0 ] && expect "none yet" grep -q "last run: none yet" <<< "$OUT"
}

t_commands_without_an_install_say_so() {
  run status
  expect "fails" [ "$CODE" -ne 0 ] && expect "says install first" grep -q "install first" <<< "$OUT"
}

t_upgrade_redeploys_the_new_source_with_the_same_settings() {
  install_ok --backfill-months 4
  make_release ai-exporter-1.1.0 1.1.0
  rm -f "$D/deployed-env.yaml" "$D"/value-*; : > "$FAKE_GCLOUD_LOG"
  run upgrade ai-exporter-1.1.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "same settings" env_has '"backfill_months": 4' &&
  expect "new source" grep -qx "cloudpi_deploy_ai-1.1.0-py3-none-any.whl" "$D/deployed-source" &&
  expect "keys untouched" ! ls "$D"/value-* > /dev/null 2>&1 &&
  expect "release recorded" grep -q "RELEASE=ai-exporter-1.1.0" "$STATE"
}

# ---- uninstall ----

t_uninstall_needs_confirmation() {
  install_ok
  run uninstall
  expect "refused without a terminal" [ "$CODE" -ne 0 ] && expect "asks for --yes" grep -q -- "--yes" <<< "$OUT" &&
  expect "nothing deleted" ! log_has "run jobs delete"
}

t_uninstall_keeps_the_focus_files_readable() {
  install_ok --alarm-email ops@example.com
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "schedule gone" [ ! -f "$D/schedule" ] && expect "job gone" [ ! -f "$D/job" ] &&
  expect "secrets gone" [ ! -f "$D/secret-cloudpi-ai-exporter-openai-admin-key" ] && [ ! -f "$D/secret-cloudpi-ai-exporter-anthropic-admin-key" ] &&
  expect "alert and channel deleted" grep -q "DELETE alertPolicies/222" "$D/monitoring.log" && grep -q "DELETE notificationChannels/111" "$D/monitoring.log" &&
  expect "service accounts gone" [ ! -f "$D/sa-$JOB_SA" ] && [ ! -f "$D/sa-$SCHED_SA" ] && [ ! -f "$D/sa-$BUILD_SA" ] &&
  expect "build role removed" log_has "projects remove-iam-policy-binding acme-billing --member serviceAccount:$BUILD_SA --role roles/cloudbuild.builds.builder" &&
  expect "bucket kept" [ -f "$D/bucket-$BUCKET" ] && expect "says kept" grep -q "are kept, readable as before by CloudPi" <<< "$OUT" &&
  expect "state removed" [ ! -f "$STATE" ] && [ ! -f "$PARAMS" ]
}

t_uninstall_with_delete_data_deletes_the_bucket() {
  older_install
  run uninstall --yes --delete-data
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "bucket deleted" log_has "storage rm --recursive gs://$OLD_BUCKET" &&
  expect "bucket gone" [ ! -f "$D/bucket-$OLD_BUCKET" ]
}

t_uninstall_dry_run_deletes_nothing() {
  older_install
  run uninstall --yes --delete-data --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "job still there" [ -f "$D/job" ] &&
  expect "bucket still there" [ -f "$D/bucket-$OLD_BUCKET" ] && expect "state kept" [ -f "$STATE" ]
}

# ---- gateway sources (spec 147 Task 26a) ----

LOGS="acme-llm-logs"
GW_STATE_FILE() { echo "$T/.cloudpi-ai-exporter-gcp.cloudpi-ai-exporter.gateway.state"; }
add_gw() { run add-gateway-source --name "${1:-litellm}" --type litellm --bucket "${2:-$LOGS}" "${@:3}"; }
grants_on() { grep -c "^gcloud storage buckets add-iam-policy-binding gs://$1 --member serviceAccount:$JOB_SA --role roles/storage.objectViewer" "$FAKE_GCLOUD_LOG"; }
revokes_on() { grep -c "^gcloud storage buckets remove-iam-policy-binding gs://$1 --member serviceAccount:$JOB_SA --role roles/storage.objectViewer" "$FAKE_GCLOUD_LOG"; }
logs_bucket() { touch "$D/bucket-$1"; }

t_gateway_commands_need_an_install() {
  add_gw litellm "$LOGS" --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "says install first" grep -q "no install found" <<< "$OUT"
}

t_add_gateway_source_grants_the_bucket_and_updates_only_the_settings() {
  install_ok --backfill-months 4; logs_bucket "$LOGS"; rm -f "$D/deployed-source"; : > "$FAKE_GCLOUD_LOG"
  add_gw litellm "$LOGS" --prefix gateway-logs --openai-projects proj_1 --no-person-ids admin
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "read access on that bucket" [ "$(grants_on "$LOGS")" -eq 1 ] &&
  expect "settings updated" [ -f "$D/updated" ] && expect "no new build" [ ! -f "$D/deployed-source" ] &&
  expect "source in the config" env_has '"gateway_sources": [{"name":"litellm","type":"litellm","storage":"gcs","bucket":"acme-llm-logs","prefix":"gateway-logs","scope":{"openai":{"projects":["proj_1"]}},"no_person_ids":["admin"]}], "gateway_account_map": []}' &&
  expect "other settings kept" env_has '"backfill_months": 4' &&
  expect "saved for upgrades" grep -qF '"gateway_sources"' "$PARAMS" &&
  expect "every call names the project" every_call_names_the_project &&
  run list-gateway-sources
  expect "listed" grep -q "litellm: litellm logs at gs://acme-llm-logs/gateway-logs/" <<< "$OUT"
}

t_the_config_with_a_gateway_is_valid_json() {
  install_ok; logs_bucket "$LOGS"
  add_gw litellm "$LOGS" --openai-all
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "valid JSON" python -c "import json, sys; line = [l for l in open(sys.argv[1]) if l.startswith('AI_EXPORTER_CONFIG')][0]; json.loads(line.split(': ', 1)[1].strip()[1:-1])" "$D/deployed-env.yaml"
}

t_gateway_values_refused_before_any_gcloud_call() {
  install_ok; : > "$FAKE_GCLOUD_LOG"
  add_gw litellm "gs://$LOGS" --openai-all
  expect "gs:// refused" [ "$CODE" -eq 2 ] &&
  add_gw litellm "$LOGS/folder" --openai-all
  expect "a folder in the bucket name refused" [ "$CODE" -eq 2 ] && expect "points at --prefix" grep -q -- "--prefix" <<< "$OUT" &&
  add_gw litellm "$LOGS" --anthropic-all --anthropic-keys k1
  expect "one scope per provider" [ "$CODE" -eq 2 ] &&
  expect "gcloud never called" [ ! -s "$FAKE_GCLOUD_LOG" ]
}

t_a_bucket_that_cannot_be_seen_is_refused_before_any_change() {
  install_ok; rm -f "$D/updated"
  add_gw litellm "$LOGS" --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "names it" grep -q "the bucket $LOGS was not found" <<< "$OUT" &&
  expect "no grant" [ "$(grants_on "$LOGS")" -eq 0 ] && expect "no update" [ ! -f "$D/updated" ] &&
  expect "nothing saved" [ ! -f "$(GW_STATE_FILE)" ]
}

t_a_refused_grant_changes_nothing() {
  install_ok; logs_bucket "$LOGS"; touch "$D/iam-denied"; rm -f "$D/updated"
  add_gw litellm "$LOGS" --openai-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "says what is needed" grep -q "change its IAM policy" <<< "$OUT" &&
  expect "no update" [ ! -f "$D/updated" ] && expect "nothing saved" [ ! -f "$(GW_STATE_FILE)" ]
}

t_overlapping_scopes_are_refused() {
  install_ok; logs_bucket "$LOGS"; logs_bucket other-logs
  add_gw one "$LOGS" --anthropic-workspaces wrkspc_1; expect "first ok ($OUT)" [ "$CODE" -eq 0 ] &&
  add_gw two other-logs --anthropic-all
  expect "refused" [ "$CODE" -ne 0 ] && expect "says overlap" grep -q "overlap the gateway source one" <<< "$OUT" &&
  add_gw three other-logs --openai-all
  expect "another provider is fine ($OUT)" [ "$CODE" -eq 0 ]
}

t_set_moves_the_read_access_to_the_new_bucket() {
  install_ok; logs_bucket "$LOGS"; logs_bucket new-logs
  add_gw litellm "$LOGS" --openai-all
  run set-gateway-source --name litellm --type litellm --bucket new-logs --openai-all
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "new bucket granted" [ "$(grants_on new-logs)" -eq 1 ] && expect "old bucket revoked" [ "$(revokes_on "$LOGS")" -eq 1 ] &&
  expect "config has the new bucket" env_has '"bucket":"new-logs"'
}

t_remove_drops_the_source_its_account_map_and_its_read_access() {
  install_ok; logs_bucket "$LOGS"
  add_gw litellm "$LOGS" --openai-all
  run add-account-map --source litellm --provider openai --account proj_1 --model-id gpt-prod
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "map in the config" env_has '"gateway_account_map": [{"source":"litellm","provider":"openai","account":"proj_1","match":{"model_id":"gpt-prod"}}]' &&
  run remove-gateway-source --name litellm
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "no gateway in the config" ! env_has "gateway_sources" &&
  expect "read access removed" [ "$(revokes_on "$LOGS")" -eq 1 ] &&
  run list-gateway-sources
  expect "none left" grep -q "no gateway sources" <<< "$OUT"
}

t_a_bucket_read_by_two_sources_keeps_its_access_until_the_last_goes() {
  install_ok; logs_bucket "$LOGS"
  add_gw one "$LOGS" --openai-all; add_gw two "$LOGS" --anthropic-all
  run remove-gateway-source --name one
  expect "kept ($OUT)" [ "$(revokes_on "$LOGS")" -eq 0 ] &&
  run remove-gateway-source --name two
  expect "removed with the last" [ "$(revokes_on "$LOGS")" -eq 1 ]
}

t_upgrade_keeps_the_gateway_sources() {
  install_ok; logs_bucket "$LOGS"; add_gw litellm "$LOGS" --openai-all
  make_release ai-exporter-1.1.0 1.1.0
  run upgrade ai-exporter-1.1.0
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "source still there" env_has '"name":"litellm"'
}

t_reinstall_keeps_the_gateway_sources() {
  install_ok; logs_bucket "$LOGS"; add_gw litellm "$LOGS" --openai-all
  install_ok --backfill-months 6
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "source still there" env_has '"name":"litellm"' &&
  expect "new setting" env_has '"backfill_months": 6'
}

t_uninstall_removes_the_log_read_access_before_the_service_account() {
  install_ok; logs_bucket "$LOGS"; add_gw litellm "$LOGS" --openai-all
  run uninstall --yes
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "revoked" [ "$(revokes_on "$LOGS")" -eq 1 ] &&
  expect "before the account goes" [ "$(grep -n "^gcloud storage buckets remove-iam-policy-binding gs://$LOGS" "$FAKE_GCLOUD_LOG" | cut -d: -f1)" -lt "$(grep -n "^gcloud iam service-accounts delete $JOB_SA" "$FAKE_GCLOUD_LOG" | cut -d: -f1)" ] &&
  expect "gateway state removed" [ ! -f "$(GW_STATE_FILE)" ]
}

t_gateway_dry_run_changes_nothing() {
  install_ok; logs_bucket "$LOGS"; rm -f "$D/updated"
  add_gw litellm "$LOGS" --openai-all --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no grant" [ "$(grants_on "$LOGS")" -eq 0 ] &&
  expect "no update" [ ! -f "$D/updated" ] && expect "nothing saved" [ ! -f "$(GW_STATE_FILE)" ] &&
  expect "shows the config" grep -q "gateway_sources" <<< "$OUT"
}

# ---- runner ----
# ---------- Langfuse sources (spec 147, langfuse-plan 4.8 - 4.9) ----------

add_lf() { run add-gateway-source --name langfuse-prod --type langfuse --bucket "$LOGS" --prefix cloudpi-export/cmproj01 --openai-projects proj_1 "$@"; }

t_add_a_langfuse_source() {
  install_ok; logs_bucket "$LOGS"; : > "$FAKE_GCLOUD_LOG"
  add_lf --connection openai-acme=openai --connection anthropic-acme=anthropic --agent-key bot --slice-keys owner,env
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source in the config" env_has '{"name":"langfuse-prod","type":"langfuse","storage":"gcs","bucket":"acme-llm-logs","prefix":"cloudpi-export/cmproj01","scope":{"openai":{"projects":["proj_1"]}},"langfuse":{"connections":{"openai-acme":"openai","anthropic-acme":"anthropic"},"agent_key":"bot","slice_keys":["owner","env"]}}' &&
  expect "read access on that bucket" [ "$(grants_on "$LOGS")" -eq 1 ] &&
  expect "valid JSON" python -c "import json, sys; line = [l for l in open(sys.argv[1]) if l.startswith('AI_EXPORTER_CONFIG')][0]; json.loads(line.split(': ', 1)[1].strip()[1:-1])" "$D/deployed-env.yaml"
}

t_bad_langfuse_sources_are_refused_before_anything_changes() {
  install_ok; logs_bucket "$LOGS"; rm -f "$D/updated"
  local bad
  for bad in "" "--connection openai-acme" "--connection openai-acme=azure" "--connection a=openai --connection a=openai"; do
    eval "add_lf $bad"
    expect "refused: $bad ($OUT)" [ "$CODE" -ne 0 ] && expect "nothing changed: $bad" [ ! -f "$D/updated" ] || return 1
  done
  run add-gateway-source --name langfuse-prod --type langfuse --bucket "$LOGS" --openai-projects proj_1 --connection a=openai
  expect "a prefix is required" [ "$CODE" -ne 0 ] && expect "says project id" grep -q "project id" <<< "$OUT" &&
  add_gw litellm "$LOGS" --openai-projects proj_2 --connection a=openai
  expect "litellm takes no connections" [ "$CODE" -ne 0 ]
}

t_langfuse_account_map_matches_on_the_connection() {
  install_ok; logs_bucket "$LOGS"; add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --connection openai-acme
  expect "added ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "map" env_has '"gateway_account_map": [{"source":"langfuse-prod","provider":"openai","account":"proj_1","match":{"connection":"openai-acme"}}]' &&
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --api-base https://x
  expect "litellm match refused for langfuse" [ "$CODE" -ne 0 ]
}

t_a_source_with_an_account_map_keeps_its_type() {
  install_ok; logs_bucket "$LOGS"; add_gw litellm "$LOGS" --openai-projects proj_a
  run add-account-map --source litellm --provider openai --account proj_a --model-id openai-proj-a
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name litellm --type langfuse --bucket "$LOGS" --prefix gateway-logs --connection openai-acme=openai --openai-projects proj_a
  expect "type change refused" [ "$CODE" -ne 0 ] && expect "says remove and add" grep -q "remove it" <<< "$OUT"
}

t_a_langfuse_account_map_names_one_of_its_connections() {
  install_ok; logs_bucket "$LOGS"; add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --connection openai-other
  expect "unknown connection refused" [ "$CODE" -ne 0 ] && expect "says so" grep -q "not one of" <<< "$OUT" &&
  run add-account-map --source langfuse-prod --provider anthropic --account wrkspc_1 --connection openai-acme
  expect "wrong provider refused" [ "$CODE" -ne 0 ]
}

t_a_new_build_accounts_role_delay_is_waited_out() {  # live test 2026-12-04
  echo 2 > "$D/build-denied"
  install_ok
  expect "installed after the role applied ($OUT)" [ "$CODE" -eq 0 ] && expect "built" [ -f "$D/built-image" ] &&
  expect "says it waits" grep -q "not active yet" <<< "$OUT"
}

t_a_build_refused_for_good_stops_with_the_reason() {
  echo 50 > "$D/build-denied"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "shows Cloud Build's error" grep -q "storage.objects.get" <<< "$OUT" &&
  expect "says the build failed" grep -q "the image build failed" <<< "$OUT" && expect "no job" [ ! -f "$D/job" ]
}

t_a_langfuse_connection_moved_to_the_other_provider_loses_its_old_account_map_entry() {  # review 2026-12-04
  install_ok; logs_bucket "$LOGS"; add_lf --connection openai-acme=openai
  run add-account-map --source langfuse-prod --provider openai --account proj_1 --connection openai-acme
  expect "map added ($OUT)" [ "$CODE" -eq 0 ] &&
  run set-gateway-source --name langfuse-prod --type langfuse --bucket "$LOGS" --prefix cloudpi-export/cmproj01 --openai-projects proj_1 --connection openai-acme=anthropic --anthropic-all
  expect "set ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no longer lists that connection" <<< "$OUT" &&
  expect "entry gone" ! grep -q '"connection":"openai-acme"' "$T/.cloudpi-ai-exporter-gcp.cloudpi-ai-exporter.gateway.state" &&
  expect "no message written into the state" ! grep -q "WARN\|no longer lists" "$T/.cloudpi-ai-exporter-gcp.cloudpi-ai-exporter.gateway.state"
}

t_a_dry_run_install_shows_the_build_command() {
  install_ok --dry-run
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "shows it" grep -q "(dry run) gcloud builds submit" <<< "$OUT"
}

t_another_build_permission_error_is_not_retried() {
  touch "$D/build-perm-denied"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "at once" ! grep -q "not active yet" <<< "$OUT" &&
  expect "shows Google's error" grep -q "PERMISSION_DENIED" <<< "$OUT"
}

# ---------- review 2026-12-04: gateway commands ----------

t_gateway_projects_and_keys_of_one_provider_are_refused() {
  install_ok; logs_bucket "$LOGS"; logs_bucket other-logs; add_gw litellm "$LOGS" --openai-projects proj_1
  add_gw keys-gw other-logs --openai-keys key_in_proj_1
  expect "refused" [ "$CODE" -ne 0 ] && expect "says same kind of scope" grep -q "same kind of scope" <<< "$OUT"
}

t_the_same_account_map_entry_twice_changes_nothing() {
  install_ok; logs_bucket "$LOGS"; add_gw litellm "$LOGS" --openai-projects proj_1
  run add-account-map --source litellm --provider openai --account proj_1 --model-id dep-1
  expect "added ($OUT)" [ "$CODE" -eq 0 ] && rm -f "$D/updated" &&
  run add-account-map --source litellm --provider openai --account proj_1 --model-id dep-1
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "says already there" grep -q "already there" <<< "$OUT" &&
  expect "no settings update" [ ! -f "$D/updated" ]
}

t_a_failed_settings_update_takes_back_the_read_access_just_given() {
  install_ok; logs_bucket "$LOGS"; touch "$D/update-fails"; : > "$FAKE_GCLOUD_LOG"
  add_gw litellm "$LOGS" --openai-projects proj_1
  expect "failed" [ "$CODE" -ne 0 ] && expect "granted first" [ "$(grants_on "$LOGS")" -eq 1 ] &&
  expect "then removed" grep -q "remove-iam-policy-binding gs://$LOGS" "$FAKE_GCLOUD_LOG" &&
  expect "says so" grep -q "removing the read access just given" <<< "$OUT"
}

# ---------- review 2026-12-04: each stack's own secrets ----------

t_two_stacks_in_one_project_keep_their_own_keys() {
  install_ok && run install --release ai-exporter-1.0.0 --bucket "$BUCKET" --region us-central1 --stack second
  expect "second install ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "its own secrets" [ -f "$D/secret-second-anthropic-admin-key" ] && [ -f "$D/secret-second-openai-admin-key" ] &&
  expect "the first stack's keys untouched" [ "$(cat "$D/value-cloudpi-ai-exporter-anthropic-admin-key")" = "$ANT_KEY" ] &&
  run uninstall --stack second --yes
  expect "uninstalled ($OUT)" [ "$CODE" -eq 0 ] && expect "its secrets gone" [ ! -f "$D/secret-second-openai-admin-key" ] &&
  expect "the first stack's secrets kept" [ -f "$D/secret-cloudpi-ai-exporter-openai-admin-key" ]
}

t_a_secret_of_that_name_not_made_by_this_install_is_refused() {
  echo "someone-else" > "$D/secret-cloudpi-ai-exporter-anthropic-admin-key"
  install_ok
  expect "refused" [ "$CODE" -ne 0 ] && expect "says whose" grep -q "is not this install's" <<< "$OUT" &&
  expect "not overwritten" [ ! -f "$D/value-cloudpi-ai-exporter-anthropic-admin-key" ]
}

t_an_install_from_before_keeps_its_shared_secret_names() {
  install_ok && sed -i '/^SECRET_/d' "$STATE"        # a state written before per-stack names
  echo "cloudpi-ai-exporter" > "$D/secret-anthropic-admin-key"; echo "cloudpi-ai-exporter" > "$D/secret-openai-admin-key"
  export OPENAI_ADMIN_KEY="sk-admin-rotated-test-only"
  run set-key openai
  expect "rotated in the old secret ($OUT)" [ "$(cat "$D/value-openai-admin-key")" = "sk-admin-rotated-test-only" ] &&
  expect "not in a new one" [ "$(cat "$D/value-cloudpi-ai-exporter-openai-admin-key")" != "sk-admin-rotated-test-only" ]
}

# ---------- a gateway from its log location only ----------

t_add_a_gateway_with_only_its_logs() {
  install_ok; logs_bucket "$LOGS"
  run add-gateway-source --logs "gs://$LOGS/gateway-logs/"
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] &&
  expect "source" env_has '[{"name":"litellm","type":"litellm","storage":"gcs","bucket":"acme-llm-logs","prefix":"gateway-logs","scope":{"anthropic":"all","openai":"all"}}]' &&
  expect "says what it splits" grep -q "every bill line of: OpenAI Anthropic" <<< "$OUT" &&
  expect "read access" [ "$(grants_on "$LOGS")" -eq 1 ] &&
  run add-gateway-source --logs "gs://$LOGS/other"
  expect "a second one needs a name" [ "$CODE" -ne 0 ] && expect "says so" grep -q -- "--name <another name>" <<< "$OUT" &&
  run add-gateway-source --logs "gs://$LOGS/other" --name second
  expect "and its own scope" [ "$CODE" -ne 0 ] && expect "says so" grep -q "give each its own scope" <<< "$OUT" &&
  run remove-gateway-source
  expect "the only one needs no name ($OUT)" [ "$CODE" -eq 0 ]
}

t_a_whole_log_bucket_is_fine() {
  install_ok; logs_bucket "$LOGS"
  run add-gateway-source --logs "gs://$LOGS"
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "no folder" env_has '"bucket":"acme-llm-logs","prefix":""'
}

t_bad_log_locations_are_refused() {
  install_ok; rm -f "$D/updated"
  local bad
  for bad in "$LOGS" "s3://$LOGS/x" gs:///x "gs://$LOGS//x"; do
    run add-gateway-source --logs "$bad"
    expect "refused: $bad ($OUT)" [ "$CODE" -eq 2 ] && expect "no update" [ ! -f "$D/updated" ] || return 1
  done
  run add-gateway-source --logs gs://a-bucket/x --bucket b-bucket; expect "not both" [ "$CODE" -eq 2 ]
}

t_changing_where_the_logs_are_keeps_the_scope() {
  install_ok; logs_bucket "$LOGS"; logs_bucket new-logs; add_gw litellm "$LOGS" --openai-projects proj_1
  run set-gateway-source --logs gs://new-logs/folder
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "new place, same scope" env_has '"bucket":"new-logs","prefix":"folder","scope":{"openai":{"projects":["proj_1"]}}'
}

t_langfuse_splits_only_the_providers_of_its_connections() {
  install_ok; logs_bucket "$LOGS"
  run add-gateway-source --logs "gs://$LOGS/export/proj" --connection oai=openai
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "langfuse, openai only" env_has '"type":"langfuse"' && env_has '"scope":{"openai":"all"}'
}

t_an_empty_log_folder_is_a_warning() {
  install_ok; logs_bucket "$LOGS"; touch "$D/no-files"
  run add-gateway-source --logs "gs://$LOGS/typo"
  expect "still added ($OUT)" [ "$CODE" -eq 0 ] && expect "warns" grep -q "no log files seen at gs://$LOGS/typo/" <<< "$OUT"
}

t_reinstalling_needs_no_bucket() {
  install_ok && run install --release ai-exporter-1.0.0 --region us-central1
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "same bucket" env_has "OUTPUT_BUCKET: '$BUCKET'"
}

t_reinstalling_keeps_the_folder() {
  install_ok --output-prefix custom; run install --release ai-exporter-1.0.0 --region us-central1
  expect "exit 0 ($OUT)" [ "$CODE" -eq 0 ] && expect "same folder" env_has "OUTPUT_PREFIX: 'custom'"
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

t_a_new_install_of_a_release_with_an_org_id_is_refused() {
  make_release ai-exporter-0.4.0 0.4.0; run install --release ai-exporter-0.4.0 --region us-central1 --bucket "$BUCKET"
  expect "refused" [ "$CODE" -ne 0 ] && expect "says so" grep -q "is too old for this script" <<< "$OUT" && expect "nothing deployed" ! log_has "run jobs deploy"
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
