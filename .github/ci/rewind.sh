#!/usr/bin/env bash
# Select before executing a test. A guest failure must never trigger a retry.
set -euo pipefail
mode=${1:?select or qualify}
case $(awk '/^vendor_id/ {print $3}' /proc/cpuinfo | sort -u) in
  AuthenticAMD) vendor=amd ;;
  GenuineIntel) vendor=intel ;;
  *) vendor=unknown ;;
esac
if [[ $vendor == unknown || ! -c /dev/kvm ]] ||
   ! /lib64/ld-linux-x86-64.so.2 --help | grep 'x86-64-v3 (supported, searched)'; then
  echo 'No supported Rewind CPU/KVM combination'
  [[ $mode == select || $GITHUB_EVENT_NAME == push ]] && exit 0
  exit 1
fi

base=".#hostedRewind.$vendor"
cached() {
  local bundle drv
  bundle=$(jq -er '.outputs.out' <<< "$qualified") || return 1
  drv=$(jq -er '.drvPath' <<< "$qualified") || return 1
  nix store verify --store "${HOMELAB_BINARY_CACHE:-https://dvicory-homelab.cachix.org}" --no-contents --sigs-needed 1 "$bundle" &&
    nix build --no-link --max-jobs 0 --builders '' --option require-sigs true "$drv^*" &&
    nix store verify --sigs-needed 1 "$bundle"
}
if [[ $mode == select ]]; then
  jq -e --arg vendor "$vendor" 'index($vendor) != null' <<< "$VENDORS" || exit 0
  if ! qualified=$(nix eval --json "$base.qualified") || ! cached; then
    echo 'Qualified closure unavailable; keeping QEMU'
    exit 0
  fi
else
  [[ $mode == qualify ]]
  nix eval --json "$base" > "$RUNNER_TEMP/rewind.json"
  qualified=$(jq -ec .qualified "$RUNNER_TEMP/rewind.json")
  if [[ $GITHUB_EVENT_NAME == push ]] && cached; then
    echo "Already qualified on $vendor"
    exit 0
  fi
fi

sudo chgrp nixbld /dev/kvm
sudo chmod 0660 /dev/kvm
printf 'extra-system-features = kvm rewind-%s\n' "$vendor" | sudo tee -a /etc/nix/nix.conf
sudo systemctl restart nix-daemon.service
if [[ $mode == select ]]; then
  echo "REWIND_VENDOR=$vendor" >> "$GITHUB_ENV"
  exit 0
fi

projection="$RUNNER_TEMP/rewind.json"
drv=$(jq -er .qualified.drvPath "$projection")
python3 .github/ci/nix_timing.py nix build --out-link "$RUNNER_TEMP/qualified" "$drv^*"
jq -e '.tests | length > 0' "$projection" >/dev/null
for name in $(jq -r '.tests | keys[]' "$projection"); do
  drv=$(jq -er --arg name "$name" '.tests[$name].drvPath' "$projection")
  start=$SECONDS
  nix build --no-link -L "$drv^*"
  echo "$vendor $name: $((SECONDS-start)) seconds" | tee -a "$GITHUB_STEP_SUMMARY"
done

drv=$(jq -er .negative.drvPath "$projection")
if nix build --no-link -L "$drv^*" > "$RUNNER_TEMP/negative.log" 2>&1; then
  echo 'Incorrect heartbeat destination passed acceptance' >&2
  exit 1
fi
grep -F 'AssertionError: fewer than 3 new pings in 360 s' "$RUNNER_TEMP/negative.log"
echo 'publish=true' >> "$GITHUB_OUTPUT"
