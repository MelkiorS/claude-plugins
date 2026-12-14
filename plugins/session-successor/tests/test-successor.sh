#!/usr/bin/env bash
# Checks scripts/successor start (an IDE window gets the first try at starting the successor; the
# background start is the fallback) and the handoff instruction from scripts/watch.sh, against a
# stand-in claude and a stand-in IDE. Run: bash plugins/session-successor/tests/test-successor.sh
# (about 10 s).
root=$(cd "$(dirname "$0")/.." && pwd); fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# Stand-in for the claude CLI. Each call is logged to $FAKE_LOG. "--bg ..." stands for starting the
# background session: from then on "agents --json" lists app-2 with pid 7777; before that, nothing.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/claude" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1" in
  agents)
    if [ -e "$FAKE_STARTED" ]; then
      printf '[\n  {\n    "pid": 7777,\n    "id": "77777777",\n    "cwd": "%s",\n    "kind": "background",\n    "name": "app-2",\n    "status": "busy"\n  }\n]\n' "$FAKE_CWD"
    else
      echo '[]'
    fi ;;
  --bg) : > "$FAKE_STARTED"; echo "backgrounded · 77777777 · app-2" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/claude"

n=0
newcase() { # a fresh HOME, project folder and handoff; $I is the inbox, $S the start file
  n=$((n + 1)); c="$tmp/case$n"; mkdir -p "$c/home" "$c/repo"
  I="$c/home/.claude/session-successor/inbox"; S="$c/home/.claude/session-successor/prompts/app-2.start.md"
  printf '%s\n' '# Task: handoff' '' 'Run `echo "$HOME"` with '"'single'"' quotes and !bang' > "$c/handoff.md"
}
ide() { # stand-in for the JetBrains plugin: claims the first launch note within 5 s (reads it, then renames it)
  ( for _ in $(seq 50); do
      for f in "$I"/*.launch; do
        [ -e "$f" ] || continue
        cp "$f" "$c/claimed" && mv -- "$f" "${f%.launch}.claimed"; exit 0
      done
      sleep 0.1
    done ) &
  idepid=$!
}
dropper() { # stand-in for a window that throws the note away (stale, or unreadable to it) instead of claiming it
  ( for _ in $(seq 50); do
      for f in "$I"/*.launch; do
        [ -e "$f" ] || continue
        rm -f -- "$f"; exit 0
      done
      sleep 0.1
    done ) &
  idepid=$!
}
start() { # start [VAR=value ...] : successor start for app-2 with the stand-ins; $st is its exit status
  env HOME="$c/home" PATH="$tmp/bin:$PATH" FAKE_LOG="$c/log" FAKE_STARTED="$c/started" FAKE_CWD="$c/repo" \
    SUCCESSOR_IDE_WAIT="${WAIT:-3}" "$@" \
    bash "$root/scripts/successor" start --name app-2 --from app --cwd "$c/repo" --prompt "$c/handoff.md" \
    > "$c/out" 2> "$c/err"
  st=$?
  [ -z "${idepid:-}" ] || wait "$idepid" 2>/dev/null; idepid=
}
last_line() { tail -n 1 "$c/out"; }
first_message() { # what the successor must receive: the fixed opening, the handoff, the fixed closing
  printf '%s\n\n%s\n\n%s\n' \
    'You are app-2. The previous session, app, ran out of context, so it wrote this handoff and stopped. Everything you need to continue the task is below. If something is waiting on the user, deal with it first, then continue from "Next".' \
    "$(cat "$c/handoff.md")" \
    'Before editing, run `git status` and the check command. If the repo differs from this note, trust the repo.'
}

# --- an IDE window on the project takes the successor ----------------------------------------------

newcase; ide; start
check "S1 an IDE claims the launch note and the old session says the successor opens in its tab" \
  '[ "$st" -eq 0 ] && [ "$(last_line)" = "Handed off to app-2 (new terminal tab in your IDE)" ]'
check "S1 the note names the successor, its folder and its effort, and nothing else" \
  '[ "$(cat "$c/claimed")" = "{\"name\":\"app-2\",\"cwd\":\"$c/repo\",\"effort\":\"max\"}" ]'
check "S1 the start file holds the first message byte for byte, shell characters included" \
  'cmp -s <(first_message) "$S"'
check "S1 nothing starts in the background and the inbox is left empty" \
  '! grep -q -- "--bg" "$c/log" 2>/dev/null && [ -z "$(ls -A "$I")" ]'

# --- no IDE window takes it: the 0.3.1 background start -------------------------------------------

newcase; WAIT=1 start
check "S2 with no IDE the successor starts in the background and the old session gives the attach command" \
  '[ "$st" -eq 0 ] && [ "$(last_line)" = "Handed off to app-2 (claude attach app-2)" ]'
check "S2 the background start edits in place at max effort, as in 0.3.1" \
  'grep -qF -- "--bg --settings {\"worktree\":{\"bgIsolation\":\"none\"}} --effort max -n app-2" "$c/log"'
check "S2 the launch note is withdrawn and the attach note for the IDE carries the pid" \
  '[ ! -e "$I/app-2.launch" ] && [ "$(cat "$I/app-2.json")" = "{\"name\":\"app-2\",\"cwd\":\"$c/repo\",\"pid\":7777}" ]'

newcase; WAIT=1 start CLAUDE_PLUGIN_OPTION_WORKTREE_GUARD=on
check "S3 worktree_guard=on keeps Claude's guard on the background start" \
  'grep -qF -- "--bg --effort max -n app-2" "$c/log" && ! grep -q -- "--settings" "$c/log"'

newcase; dropper; start
check "S5 a window that drops the note doesn't count as a tab: the successor starts in the background" \
  '[ "$(last_line)" = "Handed off to app-2 (claude attach app-2)" ] && grep -q -- "--bg" "$c/log" && [ -e "$I/app-2.json" ]'

newcase; mkdir -p "$I"; : > "$I/app-2.claimed"; WAIT=1 start
check "S7 a claim marker left by an earlier start under the same name isn't taken for a claim" \
  '[ "$(last_line)" = "Handed off to app-2 (claude attach app-2)" ] && grep -q -- "--bg" "$c/log"'

# --- the effort option --------------------------------------------------------------------------

newcase; ide; start CLAUDE_PLUGIN_OPTION_EFFORT=high
check "S4 the effort option reaches the launch note" '[[ $(cat "$c/claimed") == *\"effort\":\"high\"* ]]'

newcase; start CLAUDE_PLUGIN_OPTION_EFFORT=ultra
check "S4 an effort Claude Code doesn't know stops the start before any note or call" \
  '[ "$st" -eq 2 ] && [ ! -e "$c/log" ] && [ -z "$(ls -A "$I" 2>/dev/null)" ]'

# --- the handoff instruction --------------------------------------------------------------------

newcase
printf '%s\n' '{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":900000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}' > "$c/t.jsonl"
printf '{"session_id":"w1","transcript_path":"%s","cwd":"%s","hook_event_name":"UserPromptSubmit"}' "$c/t.jsonl" "$c/repo" \
  | HOME="$c/home" PATH="$tmp/bin:$PATH" FAKE_LOG="$c/log" FAKE_STARTED="$c/started" bash "$root/scripts/watch.sh" > "$c/out"
check "W1 the handoff instruction ends with the line successor start printed, not a fixed attach line" \
  'grep -qF "End with the last line that step 3 printed" "$c/out" && ! grep -qF "(claude attach" "$c/out"'

exit $fail
