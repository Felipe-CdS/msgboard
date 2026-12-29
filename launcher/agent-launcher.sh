#!/usr/bin/env bash
# Start an agent when someone messages it on the board, and stop it when it goes idle.
#
#   agent-launcher.sh PROFILE
#
# PROFILE is a private shell file with the settings described in docs/agent-launcher.md.
# Needs bash 3.2 or newer, curl and jq.
set -u
umask 077

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "error: $*" >&2; exit 2; }

[ $# = 1 ] || die "usage: agent-launcher.sh PROFILE"
[ -r "$1" ] || die "cannot read the profile $1"

MSGBOARD_URL=http://127.0.0.1:8765
CURSOR_FILE='' WAKE_FROM='' TOKEN_FILE='' STATE_DIR=''
START='' BUSY='' STOP=''
IDLE_SECONDS=300 CHECK_SECONDS=60 COMMAND_TIMEOUT=60 RETRY_SECONDS=30 MAX_WAKES=3
# shellcheck source=/dev/null
. "$1" || die "cannot load the profile $1"

for name in TOKEN_FILE CURSOR_FILE STATE_DIR WAKE_FROM START BUSY STOP; do
  [ -n "${!name}" ] || die "the profile does not set $name"
done
for name in IDLE_SECONDS CHECK_SECONDS COMMAND_TIMEOUT RETRY_SECONDS MAX_WAKES; do
  case "${!name}" in ''|0|*[!0-9]*) die "$name must be a positive whole number" ;; esac
done
for tool in curl jq; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
MSGBOARD_URL=${MSGBOARD_URL%/}
export MSGBOARD_URL
mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"

# ---------------------------------------------------------------- one launcher per state directory

LOCK=$STATE_DIR/lock
if ! mkdir "$LOCK" 2>/dev/null; then
  other=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then
    command=$(ps -p "$other" -o command= 2>/dev/null)   # the pid may belong to something else by now
    case "${command:-agent-launcher}" in *agent-launcher*) die "already running (pid $other)" ;; esac
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || die "another launcher is starting"
fi
echo $$ > "$LOCK/pid"
CHILD='' WAITING=''
cleanup() {
  [ -z "$WAITING" ] || kill "$WAITING" 2>/dev/null
  [ -z "$CHILD" ] || kill -TERM -- "-$CHILD" 2>/dev/null
  rm -rf "$LOCK" "$STATE_DIR/reply"
}
trap cleanup EXIT
trap 'log "launcher stopped"; exit 0' INT TERM

# Bash runs a trap at once during `wait`, but only after a foreground command has finished.
wait_child() { WAITING=$1; wait "$1"; WAITING=''; }
pause() { sleep "$1" & wait_child $!; }

# ---------------------------------------------------------------- board

# The token goes to curl on stdin, so it never shows up in the process list.
auth_header() {
  local token
  token=$(cat "$TOKEN_FILE" 2>/dev/null) || return 1
  case "$token" in '{'*) token=$(printf '%s' "$token" | jq -r '.token // empty') ;; esac
  [ -n "$token" ] || return 1
  printf 'Authorization: Bearer %s\n' "$token"
}

# activity AFTER WAIT: one page of messages addressed to the agent, in $PAGE.
activity() {
  local query="wait=$2" reply status
  [ -z "$1" ] || query="$query&after=$1"
  auth_header | curl -s -m $(($2 + 15)) -w '\n%{http_code}' -H @- "$MSGBOARD_URL/v1/activity?$query" > "$STATE_DIR/reply" &
  wait_child $!
  reply=$(cat "$STATE_DIR/reply")
  status=${reply##*$'\n'}
  PAGE=${reply%$'\n'*}
  case "$status" in
    200) printf '%s' "$PAGE" | jq -e 'has("next_cursor")' >/dev/null 2>&1 ;;
    401|403) die "the board rejected the agent's token (HTTP $status)" ;;
    *) return 1 ;;
  esac
}

# The first message on $PAGE that may wake the agent: from an allowed person, and for the agent to answer.
wake_id() {
  printf '%s' "$PAGE" | jq -r --arg from "$WAKE_FROM" '
    ($from | ascii_downcase | split(" ") | map(select(. != ""))) as $allowed
    | [.messages[]
       | select(.sender.identity_type == "user")
       | select((.sender.external_id | ascii_downcase) as $name | $allowed | index($name))
       | select(.reason == "mention" or .reason == "dm" or .suggested_responder == true)
       | .id] | first // empty'
}

next_cursor() { printf '%s' "$PAGE" | jq -r '.next_cursor // empty'; }

# The agent moves this cursor when it has handled a message. The launcher only reads it.
agent_cursor() {
  local cursor
  cursor=$(cat "$CURSOR_FILE" 2>/dev/null | tr -d '[:space:]')
  case "$cursor" in *[!0-9]*) cursor='' ;; esac
  printf '%s' "$cursor"
}

# ---------------------------------------------------------------- the agent's commands

# run COMMAND: its exit status, or 124 when it takes longer than COMMAND_TIMEOUT.
run() {
  local status waited=0
  set -m                                   # its own process group, so a timeout stops its children too
  MSGBOARD_MESSAGE_ID=${MESSAGE:-} bash -c "$1" < /dev/null &
  CHILD=$!
  set +m
  while kill -0 "$CHILD" 2>/dev/null; do
    if [ $waited -ge $((COMMAND_TIMEOUT * 5)) ]; then
      kill -TERM -- "-$CHILD" 2>/dev/null
      sleep 1
      kill -KILL -- "-$CHILD" 2>/dev/null
      wait "$CHILD" 2>/dev/null
      CHILD=''
      return 124
    fi
    sleep 0.2
    waited=$((waited + 1))
  done
  wait "$CHILD"
  status=$?
  CHILD=''
  return $status
}

# ---------------------------------------------------------------- watching and running

OPENED=$STATE_DIR/opened                   # exists while an agent this launcher started is running
WAKES=$STATE_DIR/wakes                     # one line with the message ID for each time a message woke the agent
SEEN=$STATE_DIR/seen                       # where to start when the agent has not saved a cursor yet

wakes_for() { grep -cx "$1" "$WAKES" 2>/dev/null || true; }

# Wait for a message that may wake the agent and set MESSAGE to its ID.
watch_board() {
  local after next failures=0 count
  after=$(agent_cursor)
  [ -n "$after" ] || after=$(cat "$SEEN" 2>/dev/null)
  log "watching the board"
  while :; do
    if ! activity "$after" $((${#after} ? 25 : 0)); then
      failures=$((failures + 1))
      [ $failures != 3 ] || log "the board does not answer; still trying"
      pause $((failures < 12 ? failures * 5 : 60))
      continue
    fi
    [ $failures -lt 3 ] || log "the board answers again"
    failures=0
    next=$(next_cursor)
    if [ -z "$after" ]; then               # a first run starts from now, not from the board's history
      after=${next:-0}
      echo "$after" > "$SEEN"
      continue
    fi
    MESSAGE=$(wake_id)
    if [ -n "$MESSAGE" ]; then
      count=$(wakes_for "$MESSAGE")
      if [ "${count:-0}" -lt "$MAX_WAKES" ]; then return; fi
      log "message $MESSAGE has woken the agent $count times and is still not handled; skipping it"
      after=$MESSAGE
    else
      after=${next:-$after}
    fi
    echo "$after" > "$SEEN"
  done
}

# Start the agent for MESSAGE. Fails when someone else already has it open.
start_agent() {
  local status delay=$RETRY_SECONDS
  while :; do
    log "starting the agent for message $MESSAGE"
    run "$START"
    status=$?
    case $status in
      0)
        echo "$MESSAGE" >> "$WAKES"
        echo "$MESSAGE" > "$SEEN"
        echo "$MESSAGE" > "$OPENED"
        log "the agent is running"
        return 0 ;;
      10)
        log "the agent is already open; leaving it alone"
        return 1 ;;
    esac
    log "the start command failed (exit $status); trying again in $delay s"
    pause "$delay"
    delay=$((delay * 2 > 900 ? 900 : delay * 2))
  done
}

# Wait while an agent that someone else opened is running, so that it handles its own messages.
wait_for_other() {
  while :; do
    pause "$CHECK_SECONDS"
    run "$BUSY"
    [ $? != 3 ] || return
  done
}

# Follow the running agent until it is closed.
supervise() {
  local idle_since='' now status after next
  after=$(cat "$OPENED")
  while :; do
    run "$BUSY"
    status=$?
    now=$(date +%s)
    # A new message starts the countdown again, even before the agent has picked it up.
    if activity "$after" 0; then
      [ -z "$(wake_id)" ] || idle_since=''
      next=$(next_cursor)
      after=${next:-$after}
    fi
    case $status in
      1)
        [ -n "$idle_since" ] || idle_since=$now
        if [ $((now - idle_since)) -ge "$IDLE_SECONDS" ]; then
          log "idle for $((now - idle_since)) s; stopping the agent"
          run "$STOP"
          status=$?
          if [ $status = 0 ]; then
            rm -f "$OPENED"
            log "the agent is closed"
            return
          fi
          log "the agent was not stopped (exit $status); starting the countdown again"
          idle_since=''
        fi ;;
      3)
        rm -f "$OPENED"
        log "the agent is no longer running"
        return ;;
      4)
        rm -f "$OPENED"
        log "someone else opened the agent; leaving it alone"
        return ;;
      *)                                   # 0 is busy; anything unexpected must not close the agent
        [ $status = 0 ] || log "the busy command failed (exit $status); treating the agent as busy"
        idle_since='' ;;
    esac
    pause "$CHECK_SECONDS"
  done
}

[ ! -s "$OPENED" ] || { log "following the agent started earlier"; MESSAGE=$(cat "$OPENED"); supervise; }
while :; do
  watch_board
  if start_agent; then supervise; else wait_for_other; fi
done
