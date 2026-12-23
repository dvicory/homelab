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
{
  printf 'NIX_CONFIG<<EOF\n%s\n' "${NIX_CONFIG:-}"
  nix eval --raw --file modules/nix/caches.nix --apply '
    module:
    let settings = module.flake.modules.generic.nix-common.nix.settings;
    in "extra-substituters = ${builtins.concatStringsSep " " settings.extra-substituters}\n"
      + "extra-trusted-public-keys = ${builtins.concatStringsSep " " settings.extra-trusted-public-keys}\n"
  '
  if [ -n "$R2_CACHE" ]; then
    bash .github/ci/r2.sh configure
  fi
  printf 'EOF\n'
  if [ -n "$R2_CACHE" ]; then
    printf 'HOMELAB_BINARY_CACHE=https://%s\n' "$(jq -er .host <<< "$R2_CACHE")"
  fi
} >> "$GITHUB_ENV"
