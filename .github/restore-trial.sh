#!/usr/bin/env bash
set -euo pipefail
case "$REV" in
  0197308fc850586e4fc2b2d4737de897b99dc695|84807ba634eee9021687567bb3ab11e81036b3ff|b793ca3c9861389da79a033def4ff5f26b1015c4|b9fcc48521695579052e469215510f0145ac0b4b) ;;
  *) exit 1;;
esac
test "$(git -C candidate rev-parse HEAD)" = "$REV"
test "$(git -C candidate rev-parse HEAD:.github)" = 1cb5d87f6d1542a68a1b733511b6a688f8f040a2
# Public keys and exact roots are pinned out of band, not trusted from downloaded data.
restore() {
  local dir=$1 name=$2 key store
  key=$(cat "$dir/public")
  jq -e --arg name "$name" --arg key "$key" --rawfile roots "$dir/roots" '.[$name].public == $key and .[$name].roots == $roots' .github/producer.json
  store="file://$dir/cache"
  local paths=()
  while IFS= read -r path; do paths+=("$path"); done < "$dir/roots"
  if [[ $name == seed ]]; then
    # No trial signer configured: Nix must refuse this input-addressed root.
    if nix store verify --store "$store" --option trusted-public-keys '' --sigs-needed 1 "${paths[0]}" > "$RUNNER_TEMP/refused" 2>&1; then
      echo 'Unsigned or untrusted input accepted' >&2; exit 1
    fi
    grep -E 'untrusted|not signed|not trusted' "$RUNNER_TEMP/refused"
  fi
  nix store verify --store "$store" --option trusted-public-keys "$key" --sigs-needed 1 "${paths[@]}"
  local selected=("${paths[@]}")
  if [[ $name == seed && $LANE != checks && $REV != 0197308fc850586e4fc2b2d4737de897b99dc695 ]]; then
    selected=("${paths[0]}" "${paths[2]}")
  fi
  sudo "$(command -v nix)" --extra-experimental-features 'nix-command flakes' copy --from "$store" --option extra-trusted-public-keys "$key" "${selected[@]}"
  nix store verify --option trusted-public-keys "$key" --sigs-needed 1 "${selected[@]}"
  if [[ $name == seed ]]; then
    cp "${paths[0]}" "$RUNNER_TEMP/evidence.json"
    jq -e --arg checks "${paths[1]}" --arg identity "${paths[2]}" '
      [.artifacts[]|select(.system=="x86_64-linux" and .group=="checks")|.artifact.outputs.out]==[$checks] and
      [.artifacts[]|select(.check=="identity-provision-runtime")|.artifact.outputs.out]==[$identity]' "$RUNNER_TEMP/evidence.json"
  fi
}
restore "$RUNNER_TEMP/seed" seed
if [[ -d $RUNNER_TEMP/ifd ]]; then restore "$RUNNER_TEMP/ifd" "$SYSTEM"; fi
