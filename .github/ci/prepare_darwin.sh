#!/usr/bin/env bash
# PR only. Re-evaluate the current checkout; never build Darwin checks on Linux.
set -euo pipefail
work=$RUNNER_TEMP/darwin-checks
mkdir -p "$work"
store_path='^/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-[A-Za-z0-9+._?=-]{1,211}$'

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
  [[ $path =~ $store_path && $path != *.drv ]] || native
done
nix copy --from https://dvicory-homelab.cachix.org --option require-sigs true "${paths[@]}" || native
# New import-from-derivation inputs require a native evaluator.
nix eval --max-jobs 0 --builders '' --json .#hostedCiArtifacts.aarch64-darwin \
  --apply 'p: { inherit (p) source inventory groups; artifact = p.groups.checks; }' > "$work/projection.json" || native
jq -e --arg rev "$GITHUB_SHA" '.source.revision == $rev' "$work/projection.json" || native
drv=$(jq -er .artifact.drvPath "$work/projection.json") || native
[[ $drv =~ $store_path && $drv == *.drv ]] || native
# Even signed evaluator inputs must not travel as unsigned graph members.
nix path-info --recursive --json "$drv" | jq -e 'length > 0 and all(.[]; .ca != null)' >/dev/null || native
nix copy --to "file://$work/graph?compression=zstd" "$drv" || native
# Only the current derivation and its sources travel to this run's macOS job.
# The native worker uses normal Nix content-address and signature checks.
tar -C "$work" -cf "$RUNNER_TEMP/checks.tar" projection.json graph
echo "digest=$(sha256sum "$RUNNER_TEMP/checks.tar" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
