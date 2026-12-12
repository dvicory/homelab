#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
cd "$(dirname "$0")"
case ${1:-} in
  check-r2|snapshot|show) unset GITHUB_TOKEN GH_TOKEN REST_API_BEARER ;;
  plan|apply) export REST_API_BEARER="${GITHUB_TOKEN:?Set a repository-scoped token}" ;;
  *) echo 'Usage: bash bw.sh check-r2 | snapshot | plan [args] | show [args] | apply [args]' >&2; exit 2 ;;
esac

unset BW_SESSION session credentials CLOUDFLARE_API_TOKEN AWS_SESSION_TOKEN TF_ENCRYPTION
export TF_WORKSPACE=default
private=$(mktemp -d "${TMPDIR:-/tmp}/tofu.XXXXXXXXXXXX")
cleanup() {
  rm -rf -- "$private"
  if [[ -n ${session:-} ]]; then BW_SESSION=$session bw lock >/dev/null; fi
}
trap cleanup EXIT
session=$(bw unlock --raw)
BW_SESSION=$session bw sync --nointeraction >/dev/null

# Bitwarden accepts partial names. Require the exact note and one value per field.
note() {
  BW_SESSION=$session bw get item "$1" --nointeraction | jq -er --arg name "$1" '
    select(.name == $name and .type == 2) | .fields'
}
credentials=$(note 'Homelab / Cloudflare R2 / OpenTofu' | jq -er '
  def field($key): [.[] | select(.name == $key) | .value] |
    select(length == 1) | .[0] | select(type == "string" and test("^[!-~]+$"));
  field("CLOUDFLARE_ACCOUNT_ID") as $id |
  field("AWS_ENDPOINT_URL_S3") as $url |
  select(($id | test("^[a-f0-9]{32}$")) and ($url | rtrimstr("/") == "https://\($id).r2.cloudflarestorage.com")) |
  [field("AWS_ACCESS_KEY_ID"), field("AWS_SECRET_ACCESS_KEY"), ($url | rtrimstr("/"))] |
  select(length == 3) | @tsv') || { echo 'Check the Bitwarden R2 note, fields and account endpoint.' >&2; exit 1; }
if [[ $1 != snapshot ]]; then
  mkdir -p "$private/.config/homelab/opentofu"
  note 'Homelab / OpenTofu / GitHub State Encryption' | jq -er '
    [.[] | select(.name == "passphrase") | .value] | select(length == 1) |
    .[0] | select(type == "string" and test("^[0-9a-fA-F]{64}$"))' > "$private/.config/homelab/opentofu/github.passphrase" || {
    echo 'Check the Bitwarden state encryption note and passphrase field.' >&2; exit 1
  }
fi
BW_SESSION=$session bw lock >/dev/null
unset session
IFS=$'\t' read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 <<< "$credentials"
unset credentials
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 HOME="$private"
case $1 in
  snapshot) bash snapshot.sh ;;
  check-r2) bash check-r2.sh ;;
  *) tofu init -input=false -lockfile=readonly >&2 && tofu "$@" ;;
esac
