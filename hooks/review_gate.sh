#!/bin/sh
# Reminds the agent, once per stop, to call review_work before it says a file-changing task is done, and to act on a
# review that judged the work not ready or left a decision to the user.
#
# Usage: review_gate.sh <claude|codex> <mark|reviewed|clear|stop|end>, with the host's hook input as JSON on stdin.
#   mark      a tool changed files or shipped something: remember that this session owes a review
#   reviewed  review_work answered: nothing is owed, but a not_ready or needs_owner verdict is kept
#   clear     review_work failed, so the agent must say no review ran: nothing is owed
#   stop      the agent wants to stop: if a review is owed or one held the work back, say so once, then let it stop
#   end       the session ended: forget it
# review_gate.ps1 is its twin for a Windows host that runs the hook in PowerShell.
# Both Claude Code and Codex export CLAUDE_PLUGIN_DATA, the plugin's own folder that survives updates.
# It runs after every file edit, so it starts one grep, plus mkdir on the first mark and rm to remove a marker
# (each process costs about 40 ms on Windows, and Git Bash has no jq).

host="${1}"
action="${2}"
reminder='"This task changed files or shipped something, and review_work has not run since. Before you tell the user that a task which changed files, or ran a commit, push, release, deploy, migration or deletion, is done, call review_work with the original request, the diff excerpts and the test output you observed; if review_work is unavailable or fails, say plainly that no Mind Upload review ran."'
not_ready_reminder='"The last review_work returned review_verdict not_ready. The consciousness judged this work not ready. Fix the findings that are real and call review_work again with a new review_id, or tell the user plainly that the Mind Upload review found the work not ready and why. Do not call the task done without one of the two."'
needs_owner_reminder='"The last review_work returned review_verdict needs_owner. The consciousness says the user must decide something this work raises. Put that question to the user and wait for their answer before you call the task done."'
marker_directory="${CLAUDE_PLUGIN_DATA}/pending-review"

# One switch, on unless the Claude Code user turned it off in the plugin's settings.
[ "${CLAUDE_PLUGIN_OPTION_REMIND_REVIEW_BEFORE_DONE}" = "false" ] && exit 0

# grep reads the whole input in one pass and prints only the keys the gate uses, each on its own line in input order:
# 0.24 to 0.27 s for a 3.6 MB Write in Git Bash, where the read builtin took 18 to 25 s. Only a key matches: a quote
# inside a JSON string is escaped, so a file's text that names these keys cannot. review_verdict is matched as the
# connector's result is written: as JSON (a call result's structuredContent) or escaped once (the text of the MCP
# content block Claude Code hands over). Text the review quotes can be escaped once as well, inside structuredContent.
session_pattern='"session_id" *: *"[^"]*"'
stop_hook_pattern='"stop_hook_active" *: *true'
if [ "$action" = reviewed ]; then
  hook_keys=$(LC_ALL=C grep -o -E -e "$session_pattern" -e "$stop_hook_pattern" \
    -e '"tool_response" *:' \
    -e '"review_verdict" *: *("[^"\\]*"|null)' \
    -e '\\"review_verdict\\" *: *(\\"[^"\\]*\\"|null)')
else
  # Only review_work's small result needs the verdict patterns. On a 3.6 MB Write, a mark took 0.30 s with them and
  # 0.13 s with the two keys as separate -e patterns; as one alternation it takes 0.08 s, as it did before verdicts.
  hook_keys=$(LC_ALL=C grep -o -E "$session_pattern|$stop_hook_pattern")
fi

session_id=
continued_by_stop_hook=false
after_tool_response=false
verdict_read=false
review_verdict=
set -f
IFS='
'
# Over grep's few printed lines. The first session_id is the input's own: Codex declares it first in every input
# (codex-rs/hooks/src/schema.rs), and Claude Code's hooks docs list it first but promise no key order. In any
# order, only a tool input whose own object has a session_id key could come before it. Only the first verdict key
# after the input's own tool_response key counts: both hosts put tool_response after tool_input, whose strings are
# escaped once as well, and every connector writes a review's review_verdict right after status, null when there is
# none, so whatever the review or a nickname quotes comes after it.
for matched_key in $hook_keys; do
  case "$matched_key" in
    '"stop_hook_active"'*) continued_by_stop_hook=true ;;
    '"session_id"'*)
      if [ -z "$session_id" ]; then
        session_id="${matched_key%\"}"
        session_id="${session_id##*\"}"
      fi
      ;;
    '"tool_response"'*) after_tool_response=true ;;
    *review_verdict*)
      if [ "$after_tool_response" = true ] && [ "$verdict_read" = false ]; then
        verdict_read=true
        case "$matched_key" in
          *null) ;;
          *)
            review_verdict="${matched_key%\"}"
            review_verdict="${review_verdict%\\}"
            review_verdict="${review_verdict##*\"}"
            ;;
        esac
      fi
      ;;
  esac
done
# The marker's file name comes from the input, so only a UUID-shaped id (hex digits and dashes) is used.
case "$session_id" in
  *[!0-9a-fA-F-]*) exit 0 ;;
esac
[ "${#session_id}" -eq 36 ] || exit 0
marker="${marker_directory}/${session_id}"

case "$action" in
  mark)
    [ -d "$marker_directory" ] || mkdir -p "$marker_directory"
    : > "$marker"
    ;;
  reviewed)
    case "$review_verdict" in
      # The marker keeps the verdict until a file change owes a new review or another review answers.
      not_ready|needs_owner)
        [ -d "$marker_directory" ] || mkdir -p "$marker_directory"
        printf '%s\n' "$review_verdict" > "$marker"
        ;;
      *) [ -f "$marker" ] && rm -f "$marker" ;;
    esac
    ;;
  clear|end)
    [ -f "$marker" ] && rm -f "$marker"
    ;;
  stop)
    [ -f "$marker" ] || exit 0
    # A stop that a stop hook already continued is let through, so the reminder fires at most once.
    if [ "$continued_by_stop_hook" = true ]; then
      rm -f "$marker"
      exit 0
    fi
    # An empty marker means a review is owed; a verdict in it means the last review held the work back.
    held_verdict=
    read -r held_verdict < "$marker"
    case "$held_verdict" in
      not_ready) message="$not_ready_reminder" ;;
      needs_owner) message="$needs_owner_reminder" ;;
      *) message="$reminder" ;;
    esac
    case "$host" in
      # Claude Code shows additionalContext as hook feedback, not as an error, and continues the turn.
      claude) printf '{"hookSpecificOutput":{"hookEventName":"Stop","additionalContext":%s}}\n' "$message" ;;
      # Codex documents no additionalContext for Stop; a block continues the turn with reason as the prompt.
      codex) printf '{"decision":"block","reason":%s}\n' "$message" ;;
    esac
    ;;
esac
exit 0
