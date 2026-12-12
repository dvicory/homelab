#!/usr/bin/env bash
# Jellyfin acceleration check (docs/operations/jellyfin.md, "Check hardware
# acceleration"). Run as root on the compute host. It reads state only and
# needs no playback.
#
#   sudo bash docs/operations/jellyfin-acceleration-check.sh [--transcode]
#
# --transcode also encodes five seconds of a generated 1080p test pattern
# with QSV inside the Jellyfin container and discards the output.
#
# Prints STATE (usable, degraded or software) and REASON. Exit status: 0 for
# usable or software by declaration, 1 for degraded, 2 when the check itself
# cannot run.
set -uo pipefail

project=${COMPUTE_PROJECT:-compute}
instance=${COMPUTE_INSTANCE:-compute-1}
node=/dev/dri/renderD128
ffmpeg_dir=/usr/lib/jellyfin-ffmpeg
transcode=false
passive=false
case "${1:-}" in
  "") ;;
  --transcode) transcode=true ;;
  # host-telemetry already verified the declaration. Print one fixed token,
  # never guest diagnostics, and skip both host facts and the test encode.
  --passive-qsv) passive=true ;;
  *) echo "usage: $0 [--transcode]" >&2; exit 2 ;;
esac

guest() { incus --force-local --project "$project" exec "local:$instance" --mode=non-interactive -- "$@"; }
kubectl() { guest k3s kubectl -n jellyfin "$@"; }
in_pod() { kubectl exec deployment/jellyfin -c jellyfin -- "$@"; }

host_facts() {
  echo "--- host facts"
  ls -l /dev/dri 2>&1
  if [ -e /sys/class/drm/renderD128/device ]; then
    echo "renderD128 device: $(basename "$(readlink -f /sys/class/drm/renderD128/device)")"
    echo "renderD128 driver: $(basename "$(readlink -f /sys/class/drm/renderD128/device/driver)")"
  fi
  systemctl status compute-accelerator-source.service --no-pager --lines=3 2>&1 | sed -n '1,8p'
  incus --force-local --project "$project" profile device show "local:$instance" 2>&1 | sed -n '/^gpu-render:/,/^[a-z]/p'
  echo "--- guest /dev/dri"
  guest ls -ln /dev/dri 2>&1
}

report() {
  if "$passive"; then
    echo "$1"
    exit 0
  fi
  echo "STATE: $1"
  echo "REASON: $2"
  if [ "$1" = degraded ]; then
    host_facts
    exit 1
  fi
  exit 0
}

unknown() {
  echo "STATE: unknown"
  echo "REASON: $1"
  exit 2
}

if ! "$passive"; then
  configuration=$(kubectl get configmap jellarr-configuration -o 'jsonpath={.data.config\.yml}') ||
    unknown "cannot read the Jellarr configuration from the compute guest"
  acceleration=$(printf '%s' "$configuration" | grep -o '"hardwareAccelerationType": *"[a-z0-9]*"' | grep -o '"[a-z0-9]*"$' | tr -d '"')
  echo "DECLARED: hardwareAccelerationType=${acceleration:-unset}"
  case "$acceleration" in
    none) report software "software transcoding is declared; the accelerator is not used" ;;
    qsv) ;;
    *) report degraded "the declared acceleration type is '${acceleration:-unset}', not qsv or none" ;;
  esac
fi

# One exec keeps all observations in the same container. Only an explicit
# negative observation is degradation; an exec failure is not GPU evidence.
probe=$(in_pod sh -c '
  done_with() { echo "$1"; exit 0; }
  [ -c "$1" ] || done_with missing
  owner=$(stat -c "%g %a" "$1") || exit 2
  echo "$owner"
  [ "$owner" = "506 660" ] || done_with owner
  groups=$(id -G) || exit 2
  case " $groups " in *" 506 "*) ;; *) done_with group ;; esac
  (exec 3<>"$1") 2>/dev/null || done_with open
  [ -x "$2/vainfo" ] || exit 2
  info=$("$2/vainfo" --display drm --device "$1" 2>&1)
  status=$?
  case "$status" in 126|127) exit 2 ;; esac
  driver=$(printf "%s\n" "$info" | grep -m1 "Driver version")
  echo "VAINFO: ${driver:-no driver reported} (exit $status)"
  [ "$status" = 0 ] || done_with driver
  case "$driver" in *iHD*) ;; *) done_with driver ;; esac
  case "$info" in *VAEntrypointEncSlice*) done_with usable ;; *) done_with profiles ;; esac
' sh "$node" "$ffmpeg_dir") || unknown "cannot complete the probe in the Jellyfin container"
owner=${probe%%$'\n'*}
if ! "$passive" && [[ $owner =~ ^[0-9]+\ [0-9]+$ ]]; then
  echo "NODE: $node group=${owner% *} mode=${owner#* }"
  if [[ $probe == *$'\n'VAINFO:* ]]; then
    details=${probe#*$'\n'}
    echo "${details%%$'\n'*}"
  fi
fi
case "${probe##*$'\n'}" in
  missing) report degraded "$node is missing in the Jellyfin container; the host has no render node or Incus has not attached it" ;;
  owner) report degraded "$node is group ${owner% *}, mode ${owner#* }; the grant declares group 506 (gpu-render), mode 660" ;;
  group) report degraded "the Jellyfin process does not hold group 506 (gpu-render)" ;;
  open) report degraded "the Jellyfin process cannot open $node" ;;
  driver) report degraded "$node opens, but the Intel iHD VA-API driver did not initialize on it" ;;
  profiles) report degraded "the iHD driver lists no hardware encode entry points" ;;
  usable) ;;
  *) unknown "unexpected probe result" ;;
esac

if [ "$transcode" = true ]; then
  if ! in_pod "$ffmpeg_dir/ffmpeg" -hide_banner -loglevel error \
      -init_hw_device "vaapi=va:$node" -init_hw_device qsv=qs@va -filter_hw_device qs \
      -f lavfi -i testsrc2=duration=5:size=1920x1080:rate=30 \
      -vf 'format=nv12,hwupload=extra_hw_frames=64' -c:v h264_qsv -f null - ; then
    report degraded "a QSV test encode failed in the Jellyfin container"
  fi
  echo "TRANSCODE: QSV encoded a 5 s 1080p test pattern"
fi
report usable "Jellyfin opens $node and the iHD driver lists encode profiles"
