#!/usr/bin/env bash
set -euo pipefail
projection='p: let names = [ "identity-provision-runtime" "host-telemetry-runtime" "helper-release" "helper-source" "compute-guest-upgrade" "prod-home-consumer-resilience" "prod-home-replacement" "compute-network-policy-runtime" "files/README.md" "files/CI.md" "check-flake-file" "monitoring-secret-scan" ]; in builtins.listToAttrs (map (name: {inherit name; value = p.checks.${name}.drvPath;}) names)'
nix eval --json .#hostedCiArtifacts.x86_64-linux --apply "$projection" > "$RUNNER_TEMP/base"
for rev in 7151ba6aa375b854444bf7b7ea2d10eb957814e7 e8ef38def9e9762aa082b37248b7b696a260a1cc 10a5531e638d00690b0352f5d559c74e17d7e7de 1e9f0c779cc33627f7c1e489436862ef8f17ad8c; do
  echo "Candidate $rev"
  nix eval --json "github:dvicory/homelab/$rev#hostedCiArtifacts.x86_64-linux" --apply "$projection" | jq --slurpfile base "$RUNNER_TEMP/base" '[to_entries[]|select(.value != $base[0][.key])|.key]' | tee "$RUNNER_TEMP/delta"
  case "$rev" in
    7151*) jq -e '. == ["files/README.md"]' "$RUNNER_TEMP/delta";;
    e8ef*) jq -e '. == ["host-telemetry-runtime"]' "$RUNNER_TEMP/delta";;
    10a5*) jq -e 'index("identity-provision-runtime") != null' "$RUNNER_TEMP/delta";;
    1e9f*) jq -e '(["compute-guest-upgrade","compute-network-policy-runtime","prod-home-replacement","prod-home-consumer-resilience"] - .) == []' "$RUNNER_TEMP/delta";;
  esac
done
