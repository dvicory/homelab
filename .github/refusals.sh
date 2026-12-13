#!/usr/bin/env bash
set -euo pipefail
test -c /dev/kvm
sudo chmod a+rw /dev/kvm
failures=0
refuse() {
  local rev=$1 check=$2 witness=$3 target log="$RUNNER_TEMP/$1.log"
  target="github:dvicory/homelab/$rev#checks.x86_64-linux.$check"
  echo "Expect refusal: $rev $check"
  if nix build -L --no-link "$target" > "$log" 2>&1; then
    echo "::error::Accepted $check"
    failures=$((failures+1))
  elif grep -F -m1 -- "$witness" "$log" | cut -c1-300; then
    echo "Rejected $check as expected"
  else
    tail -30 "$log" | cut -c1-300
    failures=$((failures+1))
  fi
}
refuse c11488e0890d14c9fea2e0ff1493ff4ff3c2c1a3 identity-contracts 'directory-listens'
refuse 4f3883d34ee489e77eea42dd069c53e65230bf72 '"files/README.md"' 'routes listed here come from generated manifests'
refuse d69be869129c91d935f2d647b39aefb8a5b9a3ca monitoring-heartbeat-ingestion-stop 'AssertionError: vm_free_disk_space_bytes_total'
refuse b1b6d4f71b2e98e441285f647413870ae14047bc prod-home-manifests-policy-edge-identity 'Native Kyverno Test failed:'
for check in 'check-flake-file' 'helper-source' 'helper-release' '"files/README.md"'; do
  drv=$(nix eval --raw ".#checks.x86_64-linux.$check.drvPath")
  nix build -L --no-link "$drv^*"
  nix build --rebuild -L --no-link "$drv^*"
done
test "$failures" = 0
