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
refuse 07e009b3b78fd22d03c0da3b76f52cf2854ac3ad identity-contracts 'directory-listens'
refuse 1ba143cf0b7dcb0c0e6992f313e1024537bd749b '"files/README.md"' 'routes listed here come from generated manifests'
refuse 41909a0a6b8187a87f857ca9450fcd7415e502f2 monitoring-heartbeat-ingestion-stop 'AssertionError: vm_free_disk_space_bytes_total'
refuse 50deb96e9d38fbfb9d461b755e81dfa199ff880b prod-home-manifests-policy-edge-identity 'Native Kyverno Test failed:'
for check in 'check-flake-file' 'helper-source' 'helper-release' '"files/README.md"'; do
  drv=$(nix eval --raw ".#checks.x86_64-linux.$check.drvPath")
  nix build -L --no-link "$drv^*"
  nix build --rebuild -L --no-link "$drv^*"
done
test "$failures" = 0
