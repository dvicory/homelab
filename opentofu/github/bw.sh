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
# Unlocking only proves the local password. Check the server session first:
# a rejected refresh can sign the CLI out. A fresh login also syncs the vault.
if bw login --check >/dev/null 2>&1 && bw sync --nointeraction >/dev/null; then
  session=$(bw unlock --raw)
elif [[ $(bw status | jq -er '.status') == unauthenticated ]]; then
  echo 'Bitwarden is signed out. Sign in to the CLI to continue.' >&2
  session=$(bw login --raw)
else
  echo 'Bitwarden sync failed. Not using cached credentials. For invalid_grant, run bw logout and retry.' >&2
  exit 1
fi
[[ -n $session ]] || { echo 'Bitwarden returned no vault session.' >&2; exit 1; }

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
