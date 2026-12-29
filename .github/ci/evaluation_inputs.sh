#!/usr/bin/env bash
# Signed import-from-derivation inputs are fetch hints, never test evidence.
set -euo pipefail
work=$RUNNER_TEMP/darwin-graph
mkdir -p "$work"
store_path='^/nix/store/[0-9abcdfghijklmnpqrsvwxyz]{32}-[A-Za-z0-9+._?=-]{1,211}$'

native() {
  echo 'No transferable Darwin graph; evaluate unresolved builds on macOS.'
  exit 0
}

if [[ $1 == prefetch ]]; then
  gh run download "$BASELINE" -R "$GITHUB_REPOSITORY" \
    -n "check-inventory-aarch64-darwin-checks-$BASELINE" -D "$work/base" || exit 0
  inputs=$work/base/evaluation-paths
  test -s "$inputs" || exit 0
  mapfile -t paths < "$inputs"
  for path in "${paths[@]}"; do
    [[ $path =~ $store_path && $path != *.drv ]] || exit 1
  done
  nix copy --from "${HOMELAB_BINARY_CACHE:-https://dvicory-homelab.cachix.org}" --option require-sigs true "${paths[@]}" ||
    echo "Missing signed evaluation inputs; unresolved checks will run natively."
  exit 0
fi

if [[ $1 == import ]]; then
  echo "$GRAPH_DIGEST  $RUNNER_TEMP/darwin.tar" | shasum -a 256 -c -
  tar -xf "$RUNNER_TEMP/darwin.tar" -C "$work"
  jq -e --arg rev "$GITHUB_SHA" '.source.revision == $rev' "$work/projection.json"
  jq -c --arg group "$GROUP" '.batches[$group] // empty' "$work/projection.json" > "$work/batch.json"
  [[ -s $work/batch.json ]] || native
  jq -er '.paths[]' "$work/batch.json" |
    nix copy --stdin --from "file://$work/graph" --option require-sigs true
  if [[ $GROUP == checks ]]; then
    jq -e '{fast: .members.checks, inventory, outputs: (.outputs // {})}' "$work/batch.json" > "$RUNNER_TEMP/check-projection.json"
  else
    jq -e .members "$work/batch.json" > "$RUNNER_TEMP/output-projection.json"
  fi
  exit 0
fi

[[ $1 == transfer ]]
test -s "$RUNNER_TEMP/projection.json" || exit 0
mv "$RUNNER_TEMP/projection.json" "$work/projection.json"
jq -e --arg rev "$GITHUB_SHA" '.source.revision == $rev' "$work/projection.json" || native
jq -er '.batches[].paths[]' "$work/projection.json" | sort -u > "$work/paths"
while IFS= read -r drv; do
  [[ $drv =~ $store_path && $drv == *.drv ]] || exit 1
done < "$work/paths"
# Substituted inputs can be signed rather than content-addressed. Verify
# the signatures in the exported store, not just on the source runner.
nix path-info --recursive --json --json-format 1 --stdin < "$work/paths" |
  jq -r 'to_entries[] | select(.value.ca == null) | .key' > "$work/require-signature" || native
nix copy --to "file://$work/graph?compression=zstd" --stdin < "$work/paths" || native
if [[ -s $work/require-signature ]]; then
  nix store verify --store "file://$work/graph" --no-contents --sigs-needed 1 --stdin < "$work/require-signature" || native
fi
tar -C "$work" -cf "$RUNNER_TEMP/darwin.tar" projection.json graph || native
echo "digest=$(sha256sum "$RUNNER_TEMP/darwin.tar" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
