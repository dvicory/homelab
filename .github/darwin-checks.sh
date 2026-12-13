#!/usr/bin/env bash
# PR only. Re-evaluate the current checkout; never build Darwin checks on Linux.
set -euo pipefail
work=$RUNNER_TEMP/darwin-checks
mkdir -p "$work"

native() {
  echo 'Evaluate checks on macOS: no usable cached Darwin evaluation inputs.'
  exit 0
}

# BASELINE is a successful main execution selected for proof reuse. Its
# path list is a fetch hint, not evidence of a successful check.
gh run download "$BASELINE" -R "$GITHUB_REPOSITORY" \
  -n "check-inventory-aarch64-darwin-checks-$BASELINE" -D "$work/base" || native
inputs=$work/base/evaluation-paths
test -s "$inputs" || native
mapfile -t paths < "$inputs"
for path in "${paths[@]}"; do
  [[ $path =~ ^/nix/store/[0-9a-z]{32}-(fromYAML|helm--nix-store-[^/]+)$ ]] || native
done
nix copy --from https://dvicory-homelab.cachix.org --option require-sigs true "${paths[@]}" || native
# A changed chart may need a new native import-from-derivation. In that case
# let macOS evaluate from scratch instead of attempting cross compilation.
nix eval --max-jobs 0 --builders '' --json .#hostedCiArtifacts.aarch64-darwin \
  --apply 'p: { inherit (p) source inventory groups; artifact = p.groups.checks; }' > "$work/projection.json" || native
jq -e --arg rev "$GITHUB_SHA" '.source.revision == $rev' "$work/projection.json"
drv=$(jq -er .artifact.drvPath "$work/projection.json")
nix copy --to "file://$work/graph?compression=zstd" "$drv"
# Only the current derivation and its sources travel to this run's macOS job.
# The native worker uses normal Nix content-address and signature checks.
tar -C "$work" -cf "$RUNNER_TEMP/checks.tar" projection.json graph
echo "digest=$(sha256sum "$RUNNER_TEMP/checks.tar" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
