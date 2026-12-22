#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Script: recorder.sh
# Description: Records one camera without a break, takes its events over FTP when asked to, uploads both to an rclone remote and deletes the old ones of this camera there.
# Usage: recorder.sh [-h | --help]
# Requires: Bash 4.4 or newer, rclone, ffmpeg 8 or newer, started once per camera by cameras.sh in the camera-recorder container
# Environment:
#   CAMERA_NAME       name of the camera in the log
#   CAMERA_URL        RTSP address of the main stream with the login of the camera
#   SPOOL_DIR         folder for the recordings of this camera only that wait for the upload
#   REMOTE_FOLDER     rclone remote, with a folder on it after the colon if needed, that already holds NONSTOP_FOLDER and the folder events
#   NONSTOP_FOLDER    folder under REMOTE_FOLDER for the non-stop recordings of this camera only, such as nonstop/reolink
#   NONSTOP_KEEP_FILES  number of newest non-stop recordings to keep, by file name, in the spool too
#   EVENTS_NAME_PREFIX  start of the file names of this camera's events, up to the first underscore, such as Reolink indoor
#   EVENTS_MAX_AGE    how much older than the newest event of this camera its events may get, a number with s, m, h, d or w
#   RECEIVE_EVENTS    yes runs the FTP server, which only one camera can have, no does not, default yes
#   CAMERA_FTP_USER   login the camera uses for the FTP server, needed with RECEIVE_EVENTS=yes
#   CAMERA_FTP_PASS   password the camera uses for the FTP server, needed with RECEIVE_EVENTS=yes
#   FTP_PUBLIC_IP     address the FTP server gives the camera for passive connections, needed with RECEIVE_EVENTS=yes
#   AUDIO_CODEC       copy, or aac for a camera whose sound mp4 cannot hold, default copy
#   SEGMENT_SECONDS   length of one recording file, default 600
#   RETRY_SECONDS     pause before the camera is tried again, default 30
#   LOGIN_RETRY_SECONDS  pause after the camera refused the login, default 3600
#   ROUND_SECONDS     pause between two upload and delete rounds, default 60
#   TZ                time zone of the file names
# Files:
#   /config/rclone/rclone.conf  holds the remote, writable for the token refresh
#   SPOOL_DIR/recording/        the file being recorded
#   SPOOL_DIR/ready/            finished files that wait for the upload
#   /cache/                     events that wait for the upload
# Exit codes:
#   0  stopped by SIGTERM or SIGINT
#   1  general error, or the recorder or the FTP server ended by itself
#   2  misuse (a variable is missing or malformed, a program is missing)
# -----------------------------------------------------------------------------
set -euo pipefail
IFS=$'\n\t'

readonly CACHE_DIR=/cache
readonly CAMERA_TIMEOUT_MICROSECONDS=15000000
readonly MAX_DURATION_STATUS=10
readonly WATCH_SECONDS=2
readonly MAX_DELETIONS=20
readonly CLOCK_TOLERANCE_SECONDS=86400
readonly RECORDING_NAME='^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}[+-][0-9]{4}\.mp4$'
readonly EVENT_TIME='_(20[0-9]{2}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])([01][0-9]|2[0-3])[0-5][0-9][0-5][0-9])\.[A-Za-z0-9]+$'
readonly RCLONE_LIMITS=(--retries 1 --low-level-retries 3 --contimeout 15s --timeout 60s)

work_dir=""
recorder_pid=""
ftp_pid=""
remote_failing=0

log() { printf '%s [camera-recorder] %s: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${CAMERA_NAME:-camera}" "$*"; }
die() { log "ERROR: $2" >&2; exit "$1"; }

usage() { sed -n '3,/^# --*$/{/^# --*$/d;s/^# //;p;}' "$0"; }

check_settings() {
  local name
  for name in rclone ffmpeg; do
    command -v "$name" >/dev/null || die 2 "$name is not installed"
  done
  for name in CAMERA_NAME CAMERA_URL SPOOL_DIR REMOTE_FOLDER NONSTOP_FOLDER EVENTS_NAME_PREFIX; do
    [[ -n "${!name:-}" ]] || die 2 "$name is empty"
  done
  [[ "$RECEIVE_EVENTS" =~ ^(yes|no)$ ]] || die 2 "RECEIVE_EVENTS must be yes or no"
  if [[ "$RECEIVE_EVENTS" == yes ]]; then
    for name in CAMERA_FTP_USER CAMERA_FTP_PASS FTP_PUBLIC_IP; do
      [[ -n "${!name:-}" ]] || die 2 "$name is empty"
    done
  fi
  [[ "$AUDIO_CODEC" =~ ^(copy|aac)$ ]] || die 2 "AUDIO_CODEC must be copy or aac"
  [[ "${NONSTOP_KEEP_FILES:-}" =~ ^[1-9][0-9]*$ ]] || die 2 "NONSTOP_KEEP_FILES must be a whole number of files"
  [[ "${EVENTS_MAX_AGE:-}" =~ ^[1-9][0-9]*[smhdw]$ ]] || die 2 "EVENTS_MAX_AGE must be a number with s, m, h, d or w, such as 21d"
  for name in SEGMENT_SECONDS RETRY_SECONDS LOGIN_RETRY_SECONDS ROUND_SECONDS; do
    [[ "${!name}" =~ ^[1-9][0-9]*$ ]] || die 2 "$name must be a whole number of seconds"
  done
}

# --- Recorder, runs as its own process ---------------------------------------

keep_finished() {
  if [[ -s "$1" ]]; then
    mv -- "$1" "$READY_DIR/"
  else
    rm -f -- "$1"
  fi
}

keep_leftovers() {
  local file
  for file in "$RECORDING_DIR"/*.mp4; do
    [[ -e "$file" ]] || continue
    keep_finished "$file"
  done
}

record_forever() {
  local ffmpeg_pid="" errors_pid name reason pause_seconds stopping=0 finished_files reported=""
  mkfifo "$work_dir/finished" "$work_dir/errors"
  trap 'stopping=1; [[ -z "$ffmpeg_pid" ]] || kill -TERM "$ffmpeg_pid" 2>/dev/null || true' TERM

  while ((!stopping)); do
    keep_leftovers
    finished_files=0
    { head -n 20 >"$work_dir/ffmpeg.log"; cat >/dev/null; } <"$work_dir/errors" &
    errors_pid=$!
    ffmpeg -nostdin -hide_banner -loglevel error \
      -rtsp_transport tcp -timeout "$CAMERA_TIMEOUT_MICROSECONDS" -i "$CAMERA_URL" \
      -map 0:v:0 -map '0:a:0?' -c:v copy -c:a "$AUDIO_CODEC" \
      -f segment -segment_time "$SEGMENT_SECONDS" -segment_atclocktime 1 -strftime 1 -reset_timestamps 1 \
      -segment_format mp4 -segment_format_options movflags=+hybrid_fragmented+frag_keyframe \
      -segment_list pipe:1 -segment_list_type flat \
      "$RECORDING_DIR/%Y-%m-%d_%H-%M-%S%z.mp4" >"$work_dir/finished" 2>"$work_dir/errors" &
    ffmpeg_pid=$!
    while read -r name; do
      keep_finished "$RECORDING_DIR/$name"
      finished_files=$((finished_files + 1))
      if ((finished_files == 1)); then
        log "the camera records, first finished file: $name"
        reported=""
      fi
    done <"$work_dir/finished"
    wait "$ffmpeg_pid" || true
    ffmpeg_pid=""
    wait "$errors_pid" || true
    ((!stopping)) || break

    pause_seconds="$RETRY_SECONDS"
    if ((finished_files > 0)); then
      log "the camera stopped sending, trying again every $RETRY_SECONDS seconds"
    elif grep -qE 'Unauthorized|Forbidden' "$work_dir/ffmpeg.log"; then
      pause_seconds="$LOGIN_RETRY_SECONDS"
      log "the camera refused the login, check its user and password, next try in $LOGIN_RETRY_SECONDS seconds or after a restart of the container"
    else
      reason="$(sed -E 's#rtsp://[^@]*@#rtsp://#g; s/ @ 0x[0-9a-f]+//g; q' "$work_dir/ffmpeg.log")"
      if [[ "$reported" != *"<${reason}>"* ]]; then
        log "the camera is not recorded, trying again every $RETRY_SECONDS seconds: ${reason:-ffmpeg gave no reason}"
        reported+="<${reason}>"
      fi
    fi
    sleep "$pause_seconds" &
    wait "$!" || true
  done
}

# --- Main process: FTP server, upload and deletion ---------------------------

# Ends the main process with status 1 when the process $2, called $1 in the log, is gone.
watch_process() {
  while kill -0 "$2" 2>/dev/null; do
    sleep "$WATCH_SECONDS"
  done
  log "ERROR: $1 ended by itself" >&2
  kill -USR1 "$$"
}

pause() {
  sleep "$1" &
  wait "$!"
}

run_rclone() {
  rclone "$@" "${RCLONE_LIMITS[@]}" 2>>"$work_dir/rclone.log" &
  wait "$!"
}

start_ftp_server() {
  RCLONE_USER="$CAMERA_FTP_USER" RCLONE_PASS="$CAMERA_FTP_PASS" rclone serve ftp "$REMOTE_FOLDER/events" \
    --addr :21 --passive-port 30000-30009 --public-ip "$FTP_PUBLIC_IP" \
    --cache-dir "$CACHE_DIR" --vfs-cache-mode writes --vfs-write-back 5s \
    --vfs-cache-max-age 30s --vfs-cache-poll-interval 10s &
  ftp_pid=$!
  watch_process "the FTP server" "$ftp_pid" &
  log "the FTP server started"
}

# Prints $1, a number with s, m, h, d or w, as seconds.
age_in_seconds() {
  local -A seconds=([s]=1 [m]=60 [h]=3600 [d]=86400 [w]=604800)
  printf '%d' "$((${1%?} * seconds[${1: -1}]))"
}

# Deletes the files $2 and on, listed oldest first, from folder $1, but at most the first MAX_DELETIONS of them in one call.
delete_files() {
  local folder="$1" files=("${@:2}")
  ((${#files[@]} > 0)) || return 0
  if ((${#files[@]} > MAX_DELETIONS)); then
    log "${#files[@]} old files in $folder, only the oldest $MAX_DELETIONS are deleted in this round"
    files=("${files[@]:0:MAX_DELETIONS}")
  fi
  printf '%s\n' "${files[@]}" >"$work_dir/surplus"
  run_rclone delete "$folder" --files-from-raw "$work_dir/surplus" --drive-use-trash=false
}

# Deletes the recordings directly in folder $1 except the newest $2 by file name, whatever their age. Returns 1 and deletes nothing when the listing fails.
keep_newest() {
  local recordings=()
  run_rclone lsf "$1" --files-only >"$work_dir/listing" || return 1
  mapfile -t recordings < <(grep -E "$RECORDING_NAME" "$work_dir/listing" | LC_ALL=C sort)
  ((${#recordings[@]} > $2)) || return 0
  delete_files "$1" "${recordings[@]:0:${#recordings[@]}-$2}"
}

# Prints the time stamp and the path of each event of this camera in the listing, oldest first.
own_events() {
  local path name
  while IFS= read -r path; do
    name="${path##*/}"
    [[ "$name" == "${EVENTS_NAME_PREFIX}_"* && "$name" =~ $EVENT_TIME ]] || continue
    printf '%s %s\n' "${BASH_REMATCH[1]}" "$path"
  done <"$work_dir/listing" | LC_ALL=C sort
}

# Deletes the events of this camera anywhere under folder $1 that are more than EVENTS_MAX_AGE older than its newest one, never counted from now. A time stamp over a day in the future is not taken as the newest. Returns 1 and deletes nothing when the listing fails.
delete_old_events() {
  local events=() old=() event limit newest="" newest_seconds oldest_kept
  run_rclone lsf "$1" --files-only --recursive >"$work_dir/listing" || return 1
  mapfile -t events < <(own_events)
  limit="$(date -d "@$(($(date +%s) + CLOCK_TOLERANCE_SECONDS))" +%Y%m%d%H%M%S)" || return 1
  for event in "${events[@]}"; do
    ((${event%% *} > limit)) || newest="${event%% *}"
  done
  [[ -n "$newest" ]] || return 0
  newest_seconds="$(date -d "${newest:0:4}-${newest:4:2}-${newest:6:2} ${newest:8:2}:${newest:10:2}:${newest:12:2}" +%s)" || return 1
  oldest_kept="$(date -d "@$((newest_seconds - $(age_in_seconds "$EVENTS_MAX_AGE")))" +%Y%m%d%H%M%S)" || return 1
  for event in "${events[@]}"; do
    ((${event%% *} < oldest_kept)) || break
    old+=("${event#* }")
  done
  delete_files "$1" "${old[@]}"
}

# Returns 1 when any step on the remote failed. Uploads nothing while a folder it writes to is missing, and never creates one.
remote_round() {
  local failed=0 status=0
  if [[ "$RECEIVE_EVENTS" == yes ]]; then
    run_rclone lsd "$REMOTE_FOLDER/events" >/dev/null || return 1
  fi
  run_rclone lsd "$REMOTE_FOLDER/$NONSTOP_FOLDER" >/dev/null || return 1
  [[ "$RECEIVE_EVENTS" == no || -n "$ftp_pid" ]] || start_ftp_server
  run_rclone move "$READY_DIR" "$REMOTE_FOLDER/$NONSTOP_FOLDER" --max-duration 10m --cutoff-mode soft || status=$?
  ((status == 0 || status == MAX_DURATION_STATUS)) || failed=1
  keep_newest "$REMOTE_FOLDER/$NONSTOP_FOLDER" "$NONSTOP_KEEP_FILES" || failed=1
  delete_old_events "$REMOTE_FOLDER/events" || failed=1
  return "$failed"
}

upload_and_delete_forever() {
  while true; do
    : >"$work_dir/rclone.log"
    keep_newest "$READY_DIR" "$NONSTOP_KEEP_FILES" || log "old files in $READY_DIR could not be deleted: $(tail -n 1 "$work_dir/rclone.log")"
    if remote_round; then
      ((!remote_failing)) || log "$REMOTE_FOLDER works again"
      remote_failing=0
    else
      ((remote_failing)) || log "$REMOTE_FOLDER failed, trying again every $ROUND_SECONDS seconds: $(tail -n 3 "$work_dir/rclone.log")"
      remote_failing=1
    fi
    pause "$ROUND_SECONDS"
  done
}

cleanup() {
  local exit_code=$? pids
  trap '' TERM INT USR1
  mapfile -t pids < <(jobs -pr)
  ((${#pids[@]} == 0)) || kill -TERM "${pids[@]}" 2>/dev/null || true
  [[ -z "$recorder_pid" ]] || wait "$recorder_pid" 2>/dev/null || true
  [[ -z "$work_dir" ]] || rm -rf -- "$work_dir"
  exit "$exit_code"
}

main() {
  case "${1:-}" in
    "") ;;
    -h | --help) usage; return 0 ;;
    *) usage >&2; return 2 ;;
  esac
  : "${SEGMENT_SECONDS:=600}" "${RETRY_SECONDS:=30}" "${LOGIN_RETRY_SECONDS:=3600}" "${ROUND_SECONDS:=60}" "${RECEIVE_EVENTS:=yes}" "${AUDIO_CODEC:=copy}"
  check_settings
  export -n CAMERA_URL CAMERA_FTP_USER CAMERA_FTP_PASS
  trap cleanup EXIT
  trap 'exit 0' TERM INT
  trap 'exit 1' USR1
  readonly RECORDING_DIR="$SPOOL_DIR/recording" READY_DIR="$SPOOL_DIR/ready"
  work_dir="$(mktemp -d)"
  mkdir -p "$RECORDING_DIR" "$READY_DIR"
  log "started, the newest $NONSTOP_KEEP_FILES non-stop recordings are kept in $NONSTOP_FOLDER, events of $EVENTS_NAME_PREFIX for $EVENTS_MAX_AGE before the newest one"
  record_forever &
  recorder_pid=$!
  watch_process "the recorder" "$recorder_pid" &
  upload_and_delete_forever
}

main "$@"
