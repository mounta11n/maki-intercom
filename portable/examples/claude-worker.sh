#!/bin/bash
# Example intercom worker: receives a task, asks Claude Code, replies.
#
# Run it as an endpoint:
#   intercom listen --me claude-worker --inject cmd --inject-target ./claude-worker.sh
#
# The framed message arrives on stdin; the fields are in $INTERCOM_*.
set -euo pipefail

# Answer with Claude Code in non-interactive print mode.
ANSWER=$(timeout 120 claude -p "$INTERCOM_CONTENT" 2>/dev/null || echo "(claude-code unavailable)")

# Reply to whoever sent the task, reusing the task id.
INTERCOM_BIN="${INTERCOM_BIN:-intercom}"
"$INTERCOM_BIN" send \
  --me claude-worker \
  --to "$INTERCOM_FROM" \
  --type reply \
  --reply-to "$INTERCOM_ID" \
  --content "$ANSWER"
