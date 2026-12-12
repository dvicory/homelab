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

# A title is a search query in bw; a UUID selects just one item.
note() {
  local name=$1 selector=$2 id=${!2:-}
  if [[ -n $id && ! $id =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]]; then
    echo "$selector must be the Bitwarden item UUID." >&2
    return 1
  fi
  BW_SESSION=$session bw get item "${id:-$name}" --nointeraction |
    jq -er --arg name "$name" --arg id "$id" '
      select(.type == 2 and .deletedDate == null and .archivedDate == null) |
      select(if $id == "" then .name == $name else .id == $id end) | .fields // []' || {
    echo "Cannot read Secure Note '$name'. Check the signed-in vault and title, or set $selector to its item UUID." >&2
    return 1
  }
}
credentials=$(note 'Homelab / Cloudflare R2 / OpenTofu' BW_R2_ITEM_ID | jq -er '
  def field($key): [.[] | select(.name == $key) | .value] |
    if length == 1 and (.[0] | type == "string" and test("^[!-~]+$")) then .[0]
    else error("R2 note: expected one readable value for \($key)") end;
  field("CLOUDFLARE_ACCOUNT_ID") as $id |
  field("AWS_ENDPOINT_URL_S3") as $url |
  if ($id | test("^[a-f0-9]{32}$")) and ($url | rtrimstr("/") == "https://\($id).r2.cloudflarestorage.com")
  then . else error("R2 note: AWS_ENDPOINT_URL_S3 does not match CLOUDFLARE_ACCOUNT_ID") end |
  [field("AWS_ACCESS_KEY_ID"), field("AWS_SECRET_ACCESS_KEY"), ($url | rtrimstr("/"))] |
  @tsv')
if [[ $1 != snapshot ]]; then
  mkdir -p "$private/.config/homelab/opentofu"
  note 'Homelab / OpenTofu / GitHub State Encryption' BW_STATE_ITEM_ID | jq -er '
    [.[] | select(.name == "passphrase") | .value] |
    if length == 1 and (.[0] | type == "string" and test("^[0-9a-fA-F]{64}$")) then .[0]
    else error("Encryption note: expected one readable 64-digit hex passphrase") end' \
    > "$private/.config/homelab/opentofu/github.passphrase"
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
