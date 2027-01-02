#!/usr/bin/env bash
set -euo pipefail

if [[ $RUNNER_OS == Linux && -n ${REQUIRE_KVM:-} ]]; then
  if [ -c /dev/kvm ]; then
    sudo chmod a+rw /dev/kvm
  elif [ "$REQUIRE_KVM" = true ]; then
    echo 'This check requires a native KVM runner' >&2
    exit 1
  fi
fi
if [[ $RUNNER_OS == Linux && ${REQUIRE_UID_RANGE:-} == true ]]; then
  if [ "$REQUIRE_CGROUPS" = true ]; then
    test -f /sys/fs/cgroup/cgroup.controllers
  fi
  # These settings apply only to this disposable native container lane.
  printf '%s\n' \
    'auto-allocate-uids = true' \
    'extra-system-features = uid-range' \
    'extra-experimental-features = auto-allocate-uids cgroups' \
    | sudo tee -a /etc/nix/nix.conf
  sudo systemctl restart nix-daemon.service
fi

case "${CACHIX_CACHE:-}" in
  ""|dvicory-homelab) ;;
  *) printf '%s\n' 'Unsupported CACHIX_CACHE; expected dvicory-homelab or empty.' >&2; exit 1 ;;
esac
settings=$(nix eval --json --file modules/nix/caches.nix --apply 'm: m.flake-file.nixConfig')
pin=$(jq -r '."extra-trusted-public-keys"[] | select(startswith("homelab:"))' <<< "$settings")
if [[ -n ${NIMBUS_PUBLIC_KEY:-} ]]; then
  [[ -z ${CACHIX_CACHE:-} ]] || { echo 'Select only one cache publisher' >&2; exit 1; }
  [[ $NIMBUS_PUBLIC_KEY =~ ^homelab:[A-Za-z0-9+/]{43}=$ ]] || { echo 'Invalid Nimbus public key' >&2; exit 1; }
  [[ -z $pin || $pin == "$NIMBUS_PUBLIC_KEY" ]] || { echo 'Nimbus key differs from fleet pin' >&2; exit 1; }
fi
{
  printf 'NIX_CONFIG<<EOF\n%s\n' "${NIX_CONFIG:-}"
  jq -r 'to_entries[] | .key + " = " + (.value | join(" "))' <<< "$settings"
  if [[ -n ${NIMBUS_PUBLIC_KEY:-} && -z $pin ]]; then
    printf 'extra-substituters = https://nix-cache.bzfx.net/homelab?priority=41\nextra-trusted-public-keys = %s\n' "$NIMBUS_PUBLIC_KEY"
  fi
  printf 'EOF\n'
  if [[ -n ${NIMBUS_PUBLIC_KEY:-$pin} && -z ${CACHIX_CACHE:-} ]]; then
    echo 'HOMELAB_BINARY_CACHE=https://nix-cache.bzfx.net/homelab'
  fi
} >> "$GITHUB_ENV"
