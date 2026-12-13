#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$RUNNER_TEMP"
if [[ $RUNNER_OS == Linux ]]; then
  key=$(mktemp "$RUNNER_TEMP/plan.XXXXXX")
  trap 'rm -f -- "$key"' EXIT
  nix-store --generate-binary-cache-key "plan-$GITHUB_RUN_ID" "$key" public
  drv=$(jq -er .artifact.drvPath darwin.json)
  nix path-info -Sh "$drv"
  nix copy --to "file://$RUNNER_TEMP/graph?compression=zstd&secret-key=$key" "$drv" > copy.log 2>&1 || { tail -20 copy.log; exit 1; }
  tar -cf graph.tar graph darwin.json public
  du -sh graph.tar
  echo "sha=$(sha256sum graph.tar | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
else
  echo "$DIGEST  graph.tar" | shasum -a 256 -c -
  tar -xf graph.tar
  test "$(jq -r .source darwin.json)" = "$REV"
  key=$(cat public)
  drv=$(jq -er .artifact.drvPath darwin.json)
  sudo "$(command -v nix)" --extra-experimental-features 'nix-command flakes' copy --from "file://$RUNNER_TEMP/graph" --option extra-trusted-public-keys "$key" "$drv" > copy.log 2>&1 || { tail -20 copy.log; exit 1; }
  nix build --json --no-link "$drv^*" > native-build.json
  jq -e --slurpfile expected darwin.json 'length==1 and (.[0]|{drvPath,outputs})==$expected[0].artifact' native-build.json
  test "$(cat "$(jq -er '.[0].outputs.out' native-build.json)/prod-home-policy-binding")" = "$(jq -er .binding darwin.json)"
fi
