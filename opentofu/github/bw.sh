#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
case ${1:-} in
  show|apply)
    if [[ $# != 2 || $2 == -* || ! -f $2 ]]; then
      echo "Pass one saved file to $1." >&2
      exit 2
    fi
    [[ $2 == /* ]] || set -- "$1" "$PWD/$2"
    ;;
esac
cd "$(dirname "$0")"
case ${1:-} in
  check-r2|snapshot|show) unset GITHUB_TOKEN GH_TOKEN REST_API_BEARER ;;
  plan|apply) export REST_API_BEARER="${GITHUB_TOKEN:?Set a repository-scoped token}" ;;
  *) echo 'Usage: bash bw.sh check-r2 | snapshot | plan [args] | show FILE | apply PLAN' >&2; exit 2 ;;
esac

unset BW_SESSION session credentials CLOUDFLARE_API_TOKEN AWS_SESSION_TOKEN TF_ENCRYPTION
unset TF_DATA_DIR TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_plan TF_CLI_ARGS_show TF_CLI_ARGS_apply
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

# Bitwarden searches titles and folders separately and accepts partial matches.
folders=$(BW_SESSION=$session bw list folders --search Homelab --nointeraction)
note() {
  local folder=$1 name=$2 id
  id=$(jq -er --arg folder "$folder" '
    map(select(.name == $folder)) |
    if length == 1 then .[0].id | select(type == "string" and length > 0)
    else error("Expected one Bitwarden folder: \($folder). Found \(length).") end' <<< "$folders") || return 1
  BW_SESSION=$session bw list items --folderid "$id" --search "$name" --nointeraction |
    jq -er --arg id "$id" --arg folder "$folder" --arg name "$name" '
      map(select(.folderId == $id and .name == $name and .type == 2
        and .deletedDate == null and .archivedDate == null)) |
      if length == 1 then .[0].fields // []
      else error("Expected one Secure Note named \($name) in \($folder). Found \(length).") end'
}
if [[ $1 != show ]]; then
  credentials=$(note 'Homelab/Cloudflare R2' 'OpenTofu' | jq -er '
  def field($key): [.[] | select(.name == $key) | .value] |
    if length == 1 and (.[0] | type == "string" and test("^[!-~]+$")) then .[0]
    else error("R2 note: expected one readable value for \($key)") end;
  field("CLOUDFLARE_ACCOUNT_ID") as $id |
  field("AWS_ENDPOINT_URL_S3") as $url |
  if ($id | test("^[a-f0-9]{32}$")) and ($url | rtrimstr("/") == "https://\($id).r2.cloudflarestorage.com")
  then . else error("R2 note: AWS_ENDPOINT_URL_S3 does not match CLOUDFLARE_ACCOUNT_ID") end |
  [field("AWS_ACCESS_KEY_ID"), field("AWS_SECRET_ACCESS_KEY"), ($url | rtrimstr("/"))] |
  @tsv')
fi
if [[ $1 != snapshot ]]; then
  mkdir -p "$private/.config/homelab/opentofu"
  note 'Homelab/OpenTofu' 'GitHub State Encryption' | jq -er '
    [.[] | select(.name == "passphrase") | .value] |
    if length == 1 and (.[0] | type == "string" and test("^[0-9a-fA-F]{64}$")) then .[0]
    else error("Encryption note: expected one readable 64-digit hex passphrase") end' \
    > "$private/.config/homelab/opentofu/github.passphrase"
fi
BW_SESSION=$session bw lock >/dev/null
unset session folders
export HOME="$private" TF_DATA_DIR="$private/data"
if [[ $1 == show ]]; then
  tofu init -backend=false -input=false -lockfile=readonly >&2
  tofu show "$2"
  exit
fi
IFS=$'\t' read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 <<< "$credentials"
unset credentials
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3
case $1 in
  snapshot) bash snapshot.sh ;;
  check-r2) bash check-r2.sh ;;
  *) tofu init -input=false -lockfile=readonly >&2 && tofu "$@" ;;
esac
