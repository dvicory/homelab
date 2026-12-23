#!/usr/bin/env bash
set -euo pipefail

# Only public repository variables cross into NIX_CONFIG. Reject extra settings,
# URL parameters and line breaks before emitting anything into GITHUB_ENV.
settings() {
  local fields
  fields=$(jq -ers '
    select(length == 1) | .[0] |
    select((.host | test("^([a-z0-9][a-z0-9-]*\\.)+[a-z]{2,}\\z")) and
           (.key | test("^homelab-r2-1:[A-Za-z0-9+/]{43}=\\z")) and
           (.account | test("^[0-9a-f]{32}\\z")) and
           (.bucket | test("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]\\z"))) |
    [.host, .key, .account, .bucket] | @tsv
  ' <<< "$R2_CACHE") || { echo 'Invalid R2_CACHE configuration' >&2; exit 1; }
  read -r host public_key account bucket <<< "$fields"
}

case "$1" in
  configure)
    if [[ -n ${CACHIX_CACHE:-} ]]; then
      echo 'Set only one of CACHIX_CACHE and R2_CACHE' >&2
      exit 1
    fi
    settings
    printf 'extra-substituters = https://%s?priority=41\nextra-trusted-public-keys = %s\n' "$host" "$public_key"
    ;;
  prepare)
    if [[ $SYSTEM == aarch64-darwin && -z $CHECK ]]; then
      # Only realized import-from-derivation paths, never the whole system.
      : > "$RUNNER_TEMP/r2-roots"
      if [[ -s $RUNNER_TEMP/evaluation-paths ]]; then
        cp "$RUNNER_TEMP/evaluation-paths" "$RUNNER_TEMP/r2-roots"
      fi
      exit 0
    fi
    # Never turn a VM log referencing a whole guest into a system cache.
    jq -er --slurpfile declared "$RUNNER_TEMP/artifact.json" '
      if length == 1 and .[0].drvPath == $declared[0].drvPath and .[0].outputs == $declared[0].outputs
      then .[0].outputs[] else error("runtime build does not match declared outputs") end
    ' "$RUNNER_TEMP/build.json" |
      nix path-info --stdin --json --closure-size |
      jq -r 'to_entries[] | select(.value.closureSize <= 16 * 1024 * 1024) | .key' > "$RUNNER_TEMP/r2-roots"

    # A substituted VM result may leave even its build inputs unrealized.
    check_attr=$(jq -rn --arg check "$CHECK" '$check | @json')
    nix eval --json ".#checks.$SYSTEM.$check_attr" --apply '
      check: map (root: root.drvPath + "^" + root.outputName) (check.hostedCacheRoots or [])
    ' | jq -r '.[]' > "$RUNNER_TEMP/r2-inputs"
    if [[ -s $RUNNER_TEMP/r2-inputs ]]; then
      nix build --stdin --no-link --print-out-paths < "$RUNNER_TEMP/r2-inputs" >> "$RUNNER_TEMP/r2-roots"
    fi
    ;;
  publish)
    : "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}" "${R2_SIGNING_KEY:?}"
    settings
    umask 077
    key=$(mktemp "$RUNNER_TEMP/r2-key.XXXXXX")
    trap 'rm -f "$key"' EXIT
    printf '%s' "$R2_SIGNING_KEY" > "$key"
    unset R2_SIGNING_KEY
    if [[ $(nix key convert-secret-to-public < "$key" 2>/dev/null) != "$public_key" ]]; then
      echo 'R2 signing key does not match R2_CACHE' >&2
      exit 1
    fi
    roots="$RUNNER_TEMP/r2-roots"
    if [[ -s $roots ]]; then
      nix store verify --recursive --stdin < "$roots"
      # A failed upload must not invalidate verification or authorize a retry
      # of a guest. Keep configuration, key and store checks above mandatory.
      if ! nix copy --stdin --to "s3://$bucket?endpoint=$account.r2.cloudflarestorage.com&region=auto&scheme=https&compression=zstd&secret-key=$key" < "$roots"; then
        echo "::warning::R2 upload failed; future checks may have to rebuild these paths." >&2
      fi
    fi
    ;;
  *) exit 2 ;;
esac
