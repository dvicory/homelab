#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${AWS_ENDPOINT_URL_S3:?Set the R2 endpoint}"
export AWS_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_PAGER=''
export TF_WORKSPACE=default TF_IN_AUTOMATION=1
unset TF_DATA_DIR TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_apply TF_CLI_ARGS_plan TF_CLI_ARGS_show

# Only the backend and a unique marker. Never load GitHub resources or providers.
dir=$(mktemp -d "${TMPDIR:-/tmp}/probe.XXXXXXXXXXXX")
marker=${dir##*.}
key="probe/$marker/terraform.tfstate"
state=(--bucket homelab-tofu-state)
cleanup() {
  rm -rf -- "$dir"
  aws s3api delete-object "${state[@]}" --key "$key.tflock" >/dev/null
  aws s3api delete-object "${state[@]}" --key "$key" >/dev/null
}
trap cleanup EXIT
cp backend.tf "$dir/"
printf 'output "marker" { value = "%s" }\n' "$marker" > "$dir/probe.tf"
tofu -chdir="$dir" init -input=false -backend-config="key=$key" >/dev/null
tofu -chdir="$dir" apply -input=false -auto-approve >/dev/null

printf '{"ID":"held-%s"}\n' "$marker" > "$dir/held"
aws s3api put-object "${state[@]}" --key "$key.tflock" --body "$dir/held" --if-none-match '*' >/dev/null
if tofu -chdir="$dir" plan -no-color -lock-timeout=0s > "$dir/lock.log" 2>&1 ||
   ! grep -Fq 'Error acquiring the state lock' "$dir/lock.log" || ! grep -Fq "held-$marker" "$dir/lock.log"; then
  echo 'OpenTofu did not report the held probe lock.' >&2
  exit 1
fi
aws s3api delete-object "${state[@]}" --key "$key.tflock" >/dev/null

archive=$(bash snapshot.sh "$key")
aws s3api get-object --bucket homelab-tofu-backups --key "$archive" "$dir/recovered.tfstate" >/dev/null
tofu -chdir="$dir" show -json "$dir/recovered.tfstate" | jq -e --arg marker "$marker" '.values.outputs.marker.value == $marker' >/dev/null
# Restoring over the original would let a missing write pass the final plan.
aws s3api delete-object "${state[@]}" --key "$key" >/dev/null
aws s3api put-object "${state[@]}" --key "$key" --if-none-match '*' --body "$dir/recovered.tfstate" >/dev/null
aws s3api get-object "${state[@]}" --key "$key" "$dir/restored.tfstate" >/dev/null
cmp "$dir/recovered.tfstate" "$dir/restored.tfstate"
tofu -chdir="$dir" plan -input=false -detailed-exitcode >/dev/null
printf 'R2 lock, encrypted snapshot and restore passed. Retained: %s\n' "$archive"
