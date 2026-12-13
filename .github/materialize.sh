#!/usr/bin/env bash
set -euo pipefail
umask 077
out=$RUNNER_TEMP/ifd
mkdir -p "$out/cache"
base=f61d50583b9ff87610b14cdd1d7d442a2dacf568
# Populate only the baseline. No changed candidate gets into the cache.
RECORD_EVALUATION_PATHS=true python3 .github/nix-timing.py nix eval --json ".#hostedCiArtifacts.$SYSTEM" --apply 'p: { inherit (p) source; checks = p.groups.checks; }' > "$RUNNER_TEMP/base.json"
jq -e --arg source "$base" '.source.revision == $source' "$RUNNER_TEMP/base.json"
roots=()
while IFS= read -r path; do roots+=("$path"); done < "$RUNNER_TEMP/evaluation-paths"
test "${#roots[@]}" -gt 0
echo "Actual evaluator outputs ${#roots[@]}"
key=$(mktemp "$RUNNER_TEMP/signing.XXXXXX")
trap 'rm -f -- "$key"' EXIT
nix-store --generate-binary-cache-key "eval-$SYSTEM-$GITHUB_RUN_ID" "$key" "$out/public"
nix copy --to "file://$out/cache?compression=zstd&secret-key=$key" "${roots[@]}"
printf '%s\n' "${roots[@]}" > "$out/roots"
du -sh "$out"
echo "signer=$(shasum -a 256 "$out/public"|cut -d' ' -f1)"
rm -f -- "$key"
