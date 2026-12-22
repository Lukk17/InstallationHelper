#!/bin/sh
# -----------------------------------------------------------------------------
# Script: live_picture.sh
# Copies the 4K stream of the camera to the RTSP server in this container, without
# the data blocks and the repeated time stamps that break it in Home Assistant.
# Usage: started by MediaMTX for the first viewer, stopped after the last one
# Requires: ffmpeg, a POSIX shell, run in the camera-recorder container of homelab/compose.yaml
# Variables:
#   CAMERA_URL        RTSP address of the camera with its login
#   MTX_PATH          name of the live picture, set by MediaMTX
#   LOGIN_RETRY_SECONDS  pause after the camera refused the login, default 3600
# Exit codes:
#   1  the camera refused the login less than LOGIN_RETRY_SECONDS ago
#   2  a variable is missing
#   other  the exit code of ffmpeg
# -----------------------------------------------------------------------------
set -eu

: "${CAMERA_URL:?}" "${MTX_PATH:?}"

readonly REFUSED_FILE=/tmp/login-refused
readonly ERRORS_PIPE="/tmp/errors.$$"
readonly NEXT_STAMP='max(DTS\,PREV_OUTDTS+if(gt(PREV_OUTDTS-DTS\,45000)\,2700\,4400))'

report_errors() {
  while IFS= read -r line; do
    case "$line" in
      *Unauthorized* | *Forbidden*) date +%s >"$REFUSED_FILE" ;;
    esac
    printf '%s\n' "$line" | sed 's#://[^ ]*@#://#g'
  done
}

if [ -s "$REFUSED_FILE" ]; then
  waited=$(($(date +%s) - $(cat "$REFUSED_FILE")))
  if [ "$waited" -lt "${LOGIN_RETRY_SECONDS:-3600}" ]; then
    echo "the camera refused the login ${waited} seconds ago, not trying again yet" >&2
    exit 1
  fi
  rm -f "$REFUSED_FILE"
fi

rm -f "$ERRORS_PIPE"
mkfifo "$ERRORS_PIPE"
report_errors <"$ERRORS_PIPE" >&2 &
exec 2>"$ERRORS_PIPE"
rm -f "$ERRORS_PIPE"

exec ffmpeg -nostdin -hide_banner -loglevel error \
  -rtsp_transport tcp -timeout 15000000 \
  -i "$CAMERA_URL" \
  -map 0:v:0 -map '0:a:0?' -c:v copy -c:a aac \
  -bsf:v "filter_units=remove_types=39|40,setts=dts=${NEXT_STAMP}:pts=${NEXT_STAMP}" \
  -max_interleave_delta 1 -f rtsp -rtsp_transport tcp "rtsp://127.0.0.1:8554/$MTX_PATH"
