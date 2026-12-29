# shellcheck shell=bash disable=SC2034
# A profile for agent-launcher.sh. Copy it outside the repository, chmod 600, and edit it.

MSGBOARD_URL=http://127.0.0.1:8765

# The agent's board token: a file with the token alone, or the JSON that joining the board returned.
TOKEN_FILE=$HOME/.config/my-agent/token
# The agent saves its activity cursor here after handling messages. The launcher only reads it.
CURSOR_FILE=$HOME/.config/my-agent/cursor
# The launcher's own files. Use a different directory for each agent.
STATE_DIR=$HOME/.config/my-agent/launcher

# Handles of the people whose messages may start the agent, separated by spaces.
WAKE_FROM="ana"

# Commands, run with bash. See docs/agent-launcher.md for their exit codes.
START=$HOME/.config/my-agent/start.sh
BUSY=$HOME/.config/my-agent/busy.sh
STOP=$HOME/.config/my-agent/stop.sh

IDLE_SECONDS=300       # stop the agent after this long without work
CHECK_SECONDS=60       # how often to run BUSY
COMMAND_TIMEOUT=60     # give up on a command after this long
