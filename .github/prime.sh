#!/usr/bin/env bash
set -euo pipefail
umask 077
catalog=$RUNNER_TEMP/catalog.json
out=$RUNNER_TEMP/transfer
mkdir -p "$out/cache"
test "$(git rev-parse HEAD)" = "$(jq -r .source "$catalog")"
test -c /dev/kvm
sudo chmod a+rw /dev/kvm
nix eval --json .#hostedCiArtifacts.x86_64-linux --apply 'p: { checks = p.groups.checks; identity = p.checks.identity-provision-runtime; }' > "$RUNNER_TEMP/targets.json"
jq -e --slurpfile targets "$RUNNER_TEMP/targets.json" '
  [.artifacts[]|select(.system=="x86_64-linux" and .group=="checks")|.artifact]==[$targets[0].checks] and
  [.artifacts[]|select(.check=="identity-provision-runtime")|.artifact]==[$targets[0].identity]' "$catalog"
export CATALOG=$catalog
proof=$(nix build --impure --no-link --print-out-paths --expr 'let f=builtins.getFlake (toString ./.); in f.inputs.nixpkgs.legacyPackages.x86_64-linux.writeText "verified-baseline.json" (builtins.readFile (builtins.getEnv "CATALOG"))')
mapfile -t paths < <(jq -r '.[].drvPath + "^*"' "$RUNNER_TEMP/targets.json")
nix build --no-link --json --max-jobs 2 --cores 2 --keep-going "${paths[@]}" > "$RUNNER_TEMP/built.json"
jq -e --slurpfile targets "$RUNNER_TEMP/targets.json" 'map({drvPath,outputs})|sort_by(.drvPath)==($targets[0]|[.[]]|sort_by(.drvPath))' "$RUNNER_TEMP/built.json"
mapfile -t roots < <(jq -r '.[].outputs.out' "$RUNNER_TEMP/built.json")
[[ ${#roots[@]} == 2 ]]
nix path-info -Sh "${roots[@]}" "$proof"
key=$(mktemp "$RUNNER_TEMP/signing.XXXXXX")
trap 'rm -f -- "$key"' EXIT
nix-store --generate-binary-cache-key "trial-$GITHUB_RUN_ID" "$key" "$out/public"
store="file://$out/cache"
nix copy --to "$store?compression=zstd&secret-key=$key" "$proof" "${roots[@]}"
printf '%s\n' "$proof" "${roots[@]}" > "$out/roots"
nix store verify --store "$store" --option trusted-public-keys "$(cat "$out/public")" --sigs-needed 1 "$proof" "${roots[@]}"
# Pin the ephemeral signer independently of the downloaded cache.
echo "signer=$(sha256sum "$out/public"|cut -d' ' -f1)"
du -sh "$out"
