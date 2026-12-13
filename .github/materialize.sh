#!/usr/bin/env bash
set -euo pipefail
umask 077
out=$RUNNER_TEMP/ifd
mkdir -p "$out/cache"
base=7339beccff5b46d21aea257691da76d85bb57bb2
# Populate only the baseline. No changed candidate gets into the cache.
time nix eval --json ".#hostedCiArtifacts.$SYSTEM" --apply 'p: { inherit (p) source; checks = p.groups.checks; }' > "$RUNNER_TEMP/base.json"
jq -e --arg source "$base" '.source.revision == $source' "$RUNNER_TEMP/base.json"
roots=()
for p in /nix/store/*-fromYAML /nix/store/*-helm--nix-store-*; do
  if [[ -f "$p" && "$p" != *.drv ]]; then roots+=("$p"); fi
done
[[ ${#roots[@]} -ge 24 ]]
key=$(mktemp "$RUNNER_TEMP/signing.XXXXXX")
trap 'rm -f -- "$key"' EXIT
nix-store --generate-binary-cache-key "eval-$SYSTEM-$GITHUB_RUN_ID" "$key" "$out/public"
nix copy --to "file://$out/cache?compression=zstd&secret-key=$key" "${roots[@]}"
printf '%s\n' "${roots[@]}" > "$out/roots"
du -sh "$out"
echo "signer=$(shasum -a 256 "$out/public"|cut -d' ' -f1)"
rm -f -- "$key"
