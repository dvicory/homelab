#!/usr/bin/env bash
set -euo pipefail
projection='p: let names = [ "identity-provision-runtime" "host-telemetry-runtime" "helper-release" "helper-source" "compute-guest-upgrade" "prod-home-consumer-resilience" "prod-home-replacement" "compute-network-policy-runtime" "files/README.md" "files/CI.md" "check-flake-file" "monitoring-secret-scan" ]; in builtins.listToAttrs (map (name: {inherit name; value = p.checks.${name}.drvPath;}) names)'
nix eval --json .#hostedCiArtifacts.x86_64-linux --apply "$projection" > "$RUNNER_TEMP/base"
for rev in b18da19a339bc0f8d332f89b477486ac525a118e 57a100517ef65523503eb408c98582420b86223f 7c79ab3a381c13b04be3f2c82a88ec2a7a474bac bd54bc46a5680cc4352e1855024e99fae252af05; do
  echo "Candidate $rev"
  nix eval --json "github:dvicory/homelab/$rev#hostedCiArtifacts.x86_64-linux" --apply "$projection" | jq --slurpfile base "$RUNNER_TEMP/base" '[to_entries[]|select(.value != $base[0][.key])|.key]' | tee "$RUNNER_TEMP/delta"
  case "$rev" in
    b18d*) jq -e '. == ["files/README.md"]' "$RUNNER_TEMP/delta";;
    57a1*) jq -e '. == ["host-telemetry-runtime"]' "$RUNNER_TEMP/delta";;
    7c79*) jq -e 'index("identity-provision-runtime") != null' "$RUNNER_TEMP/delta";;
    bd54*) jq -e '(["compute-guest-upgrade","compute-network-policy-runtime","prod-home-replacement","prod-home-consumer-resilience"] - .) == []' "$RUNNER_TEMP/delta";;
  esac
done
