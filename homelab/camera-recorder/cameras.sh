#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Script: cameras.sh
# Description: Runs one recorder.sh per camera and the live picture side by side in the camera-recorder container. One that ends by itself is started again and never stops the others.
# Usage: cameras.sh [-h | --help]
# Requires: Bash 5.1 or newer, setsid, recorder.sh, mediamtx with live_picture.sh, run by the camera-recorder container of homelab/compose.yaml
# Environment:
#   CAMERAS                names of the cameras to record, small letters, with a space between them, such as reolink tapo
#   <NAME>_CAMERA_HOST       address of the camera, where <NAME> is its name in capital letters, such as TAPO_CAMERA_HOST
#   <NAME>_CAMERA_RTSP_PATH  path of its main stream, without the leading slash
#   <NAME>_CAMERA_USER       login of the camera
#   <NAME>_CAMERA_PASS       password of the camera
#   <NAME>_<SETTING>       any setting of recorder.sh for this camera only. A setting without a name counts for every camera
#   LIVE_PICTURE_CAMERA    name of the camera whose live picture is offered, empty for none
#   RETRY_SECONDS          pause before a part that ended is started again, and before a camera is tried again, default 30
# Files:
#   /spool/<name>/         recordings of the camera that wait for the upload
# Exit codes:
#   0  stopped by SIGTERM or SIGINT
#   1  general error, or no part is left that can run
#   2  misuse (a variable is missing or malformed)
# -----------------------------------------------------------------------------
set -euo pipefail
IFS=$'\n\t'

readonly PROGRAM_DIR=/usr/local/bin
readonly LIVE_PICTURE="the live picture"
readonly MISUSE_STATUS=2

declare -A parts=()

log() { printf '%s [camera-recorder] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $2" >&2; exit "$1"; }

usage() { sed -n '3,/^# --*$/{/^# --*$/d;s/^# //;p;}' "$0"; }

# Prints $1 percent-encoded byte by byte for the login part of a URL.
urlencode() {
  local LC_ALL=C text="$1" encoded="" char code hex i
  for ((i = 0; i < ${#text}; i++)); do
    char="${text:i:1}"
    case "$char" in
      [a-zA-Z0-9._~-]) encoded+="$char" ;;
      *)
        printf -v code '%d' "'$char"
        printf -v hex '%%%02X' "$((code & 255))"
        encoded+="$hex"
        ;;
    esac
  done
  printf '%s' "$encoded"
}

# Exports CAMERA_URL, with the login in it, of the camera $1.
export_camera_url() {
  local prefix="${1^^}_CAMERA" setting name
  for setting in HOST RTSP_PATH USER PASS; do
    name="${prefix}_${setting}"
    [[ -n "${!name:-}" ]] || die "$MISUSE_STATUS" "$name is empty"
  done
  local host="${prefix}_HOST" path="${prefix}_RTSP_PATH" user="${prefix}_USER" pass="${prefix}_PASS"
  export CAMERA_URL
  CAMERA_URL="rtsp://$(urlencode "${!user}"):$(urlencode "${!pass}")@${!host}:554/${!path}"
}

run_recorder() {
  local camera="$1" name
  export_camera_url "$camera"
  for name in $(compgen -v "${camera^^}_"); do
    [[ "$name" == "${camera^^}_CAMERA_"@(HOST|RTSP_PATH|USER|PASS) ]] || export "${name#*_}=${!name}"
  done
  export CAMERA_NAME="$camera" SPOOL_DIR="/spool/$camera"
  exec setsid /bin/bash "$PROGRAM_DIR/recorder.sh"
}

run_live_picture() {
  export_camera_url "$LIVE_PICTURE_CAMERA"
  exec setsid "$PROGRAM_DIR/mediamtx" /etc/mediamtx.yml
}

# Starts the part $1, a camera name or LIVE_PICTURE, after $2 seconds, as the leader of its own process group.
start_part() {
  {
    sleep "$2"
    if [[ "$1" == "$LIVE_PICTURE" ]]; then
      run_live_picture
    else
      run_recorder "$1"
    fi
  } &
  parts[$!]="$1"
}

keep_parts_running() {
  local ended status
  while ((${#parts[@]} > 0)); do
    status=0
    wait -n -p ended "${!parts[@]}" || status=$?
    kill -KILL -- "-$ended" 2>/dev/null || true
    if ((status == MISUSE_STATUS)); then
      log "ERROR: ${parts[$ended]} has a wrong setting and stays off until the container is started again" >&2
    else
      log "ERROR: ${parts[$ended]} ended by itself with status $status, starting it again in $RETRY_SECONDS seconds" >&2
      start_part "${parts[$ended]}" "$RETRY_SECONDS"
    fi
    unset "parts[$ended]"
  done
  die 1 "no part is left that can run"
}

cleanup() {
  local exit_code=$?
  trap '' TERM INT
  if ((${#parts[@]} > 0)); then
    kill -TERM "${!parts[@]}" 2>/dev/null || true
    wait "${!parts[@]}" 2>/dev/null || true
  fi
  exit "$exit_code"
}

main() {
  local cameras camera name
  case "${1:-}" in
    "") ;;
    -h | --help) usage; return 0 ;;
    *) usage >&2; return "$MISUSE_STATUS" ;;
  esac
  : "${RETRY_SECONDS:=30}" "${LIVE_PICTURE_CAMERA:=}"
  [[ "$RETRY_SECONDS" =~ ^[1-9][0-9]*$ ]] || die "$MISUSE_STATUS" "RETRY_SECONDS must be a whole number of seconds"
  [[ "${CAMERAS:-}" =~ ^[a-z][a-z0-9]*(\ [a-z][a-z0-9]*)*$ ]] || die "$MISUSE_STATUS" "CAMERAS must be names in small letters with a space between them"
  export RETRY_SECONDS
  IFS=' ' read -ra cameras <<<"$CAMERAS"
  for camera in "${cameras[@]}" ${LIVE_PICTURE_CAMERA:+"$LIVE_PICTURE_CAMERA"}; do
    for name in $(compgen -v "${camera^^}_"); do
      export -n "${name?}"
    done
  done
  trap cleanup EXIT
  trap 'exit 0' TERM INT
  for camera in "${cameras[@]}"; do
    start_part "$camera" 0
  done
  [[ -z "$LIVE_PICTURE_CAMERA" ]] || start_part "$LIVE_PICTURE" 0
  keep_parts_running
}

main "$@"
