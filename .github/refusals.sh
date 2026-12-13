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
refuse 98ad81c03f23e721e90c8c357d9c85808ce78370 identity-contracts 'directory-listens'
refuse b9fcc48521695579052e469215510f0145ac0b4b '"files/README.md"' 'routes listed here come from generated manifests'
refuse 861effffd54b495c7bed185a32626f0201e2b598 monitoring-heartbeat-ingestion-stop 'AssertionError: vm_free_disk_space_bytes_total'
refuse ad458d0fb4ea4120f180d2ab26c73bcd379482af prod-home-manifests-policy-edge-identity 'Native Kyverno Test failed:'
test "$failures" = 0
