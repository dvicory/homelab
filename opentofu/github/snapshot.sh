#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${AWS_ENDPOINT_URL_S3:?Set the R2 endpoint}"
export AWS_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required

dir=$(mktemp -d "${TMPDIR:-/tmp}/snapshot.XXXXXXXXXXXX")
trap 'rm -rf -- "$dir"' EXIT
source_key=${1:-github/terraform.tfstate}
aws s3api get-object --bucket homelab-tofu-state --key "$source_key" "$dir/state" >/dev/null
jq -es 'length == 1 and (.[0] | .encryption_version and (.encrypted_data | type == "string" and length > 0))' "$dir/state" >/dev/null || {
  echo 'Refusing to archive state without an OpenTofu encryption envelope.' >&2
  exit 1
}

key="${source_key%/*}/$(date -u +%Y%m%dT%H%M%SZ)-${dir##*.}.tfstate"
archive=(--bucket homelab-tofu-backups --key "$key")
aws s3api put-object "${archive[@]}" --if-none-match '*' --body "$dir/state" >/dev/null
aws s3api get-object "${archive[@]}" "$dir/copy" >/dev/null
cmp "$dir/state" "$dir/copy"
printf '%s\n' "$key"
