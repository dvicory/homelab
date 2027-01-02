#!/usr/bin/env bash
set -euo pipefail
cd "$RUNNER_TEMP"

stage() {
  nix copy --to "file://$PWD/candidate/store?compression=zstd" --stdin < candidate/roots
  echo 'ready=true' >> "$GITHUB_OUTPUT"
}

case "$1" in
  packages)
    # Package jobs may also build outputs that are not public cache roots.
    jq -es --arg system "$SYSTEM" --argjson attempt "$GITHUB_RUN_ATTEMPT" \
      --slurpfile packages packages.json '
      select(length == 1) | .[0] as $bundle | all($packages[0] | to_entries[];
        . as $pkg |
        {role:"build", system:$system, group:"packages", check:$pkg.key} as $id |
        [$bundle.receipts[] | select({role,system,group,check} == $id)] as $rows |
        [$bundle.artifacts[] | select({role,system,group,check} == $id) | .artifact] == [$pkg.value]
        and ($rows | length == 1) and ($rows[0] |
          .attempt == $attempt and (has("reusedFrom") | not) and .checks == [] and
          (.build | map({drvPath,outputs})) == [$pkg.value])
      )' groups.json >/dev/null
    ;;
  shared)
    [[ $SYSTEM == x86_64-linux ]]
    ;;
  approve)
    [[ -d incoming/store && -f incoming/roots ]]
    unsafe=$(find incoming ! -type d ! -type f -print -quit)
    [[ -z $unsafe ]]
    shopt -s dotglob
    files=(incoming/*)
    [[ ${#files[@]} -eq 2 ]]
    # Trust only the publisher's own projection. Match whole, newline-terminated paths.
    APPROVED=$(jq -ce --rawfile paths incoming/roots '
      [.[].outputs[]] as $allowed |
      ($paths | split("\n") | .[:-1]) as $roots |
      select(($roots | length) > 0 and ($roots | unique | length) == ($roots | length)
        and $paths == ($roots | join("\n") + "\n")
        and all($roots[]; . as $root |
          test("\\A/nix/store/[0-9a-z]{32}-[A-Za-z0-9+._?=-]+\\z") and
          (endswith(".drv") | not) and ($allowed | index($root) != null))) |
      [$paths]' packages.json)
    EXPECTED=1
    ;;
esac

case "$1" in
  packages|shared)
    mkdir candidate
    jq -r '[.[].outputs[]] | unique[]' packages.json > declared
    while IFS= read -r root; do
      if ! nix store verify --store "$HOMELAB_BINARY_CACHE" --recursive --no-contents --sigs-needed 1 "$root" >/dev/null; then
        printf '%s\n' "$root"
      fi
    done < declared > candidate/roots
    [[ -s candidate/roots ]] || exit 0
    if [[ $1 == shared ]]; then
      # Realise just the missing outputs; Nix reuses valid local paths and substitutes.
      jq -r --rawfile missing candidate/roots '
        ($missing | split("\n")) as $roots |
        .[] | .drvPath as $drv | .outputs | to_entries[] |
        select(.value as $path | $roots | index($path)) | $drv + "^" + .key
      ' packages.json | sort -u | nix build --stdin --no-link --print-out-paths | LC_ALL=C sort -u > built
      cmp candidate/roots built
    fi
    stage
    ;;
  stage)
    mkdir candidate
    if [[ $SYSTEM == aarch64-darwin ]]; then
      [[ -s evaluation-paths ]] || exit 0
      cp evaluation-paths candidate/roots
    elif [[ $CHECK == rewind ]]; then
      readlink -f qualified > candidate/roots
    else
      # A small test log can refer to an entire VM. Limit its closure, not its file size.
      jq -er --slurpfile expected artifact.json '
        if length == 1 and .[0].drvPath == $expected[0].drvPath and .[0].outputs == $expected[0].outputs
        then .[0].outputs[] else error("runtime output mismatch") end' build.json |
        nix path-info --stdin --json --closure-size |
        jq -r 'to_entries[] | select(.value.closureSize <= 16 * 1024 * 1024) | .key' > candidate/roots
    fi
    [[ -s candidate/roots ]] || exit 0
    if nix store verify --store "$HOMELAB_BINARY_CACHE" --recursive --no-contents --sigs-needed 1 --stdin < candidate/roots; then
      exit 0
    fi
    stage
    ;;
  approve|import)
    # The hosted VM is disposable. Never import unsigned closures on a fleet
    # machine or self-hosted runner. Do not execute the transferred programs.
    [[ $RUNNER_ENVIRONMENT == github-hosted && $RUNNER_OS == Linux ]]
    shopt -s nullglob
    lists=(incoming/*/roots)
    if [[ -e incoming/roots ]]; then lists=(incoming/roots); fi
    [[ ${#lists[@]} -eq $EXPECTED && $EXPECTED -gt 0 ]]
    for list in "${lists[@]}"; do
      cache="file://$PWD/${list%/*}/store"
      jq -e --rawfile paths "$list" 'index($paths) != null' <<< "$APPROVED" >/dev/null
      nix store verify --store "$cache" --recursive --no-trust --stdin < "$list"
      nix copy --from "$cache" --no-check-sigs --stdin < "$list"
    done
    sort -u "${lists[@]}" > approved
    ;;
  push)
    : "${NIMBUS_AUTH_TOKEN:?Missing scoped Nimbus token}"
    "$NIMBUS_CLI/bin/nimbus" push --stdin homelab < approved
    ;;
  check)
    # Nimbus looks up metadata through Nix but dumps the logical /nix/store path.
    # Use a path absent from the runner's store to exercise both operations.
    export RUNNER_TEMP
    RUNNER_TEMP=$(mktemp -d)
    trap 'chmod -R u+w "$RUNNER_TEMP"; rm -rf "$RUNNER_TEMP"' EXIT
    cd "$RUNNER_TEMP"
    mkdir source incoming
    echo "$RUNNER_TEMP" > payload
    root=$(nix-store --store "$PWD/source" --add payload)
    nix copy --from "$PWD/source" --to "file://$PWD/incoming/store" "$root"
    printf '%s\n' "$root" > incoming/roots
    # Valid NAR bytes alone do not authorize publication.
    jq -n --arg other "$root-other" '{client:{outputs:{out:$other}}}' > packages.json
    if bash "$GITHUB_WORKSPACE/.github/ci/nimbus.sh" approve; then
      echo 'Accepted an output outside the public package projection' >&2
      exit 1
    fi
    jq -n --arg root "$root" '{client:{outputs:{out:$root}}}' > packages.json
    bash "$GITHUB_WORKSPACE/.github/ci/nimbus.sh" approve
    nix-store --check-validity "$root"
    nix-store --dump "$root" | cmp - <(nix-store --dump "$PWD/payload")
    ;;
  *) exit 2 ;;
esac
