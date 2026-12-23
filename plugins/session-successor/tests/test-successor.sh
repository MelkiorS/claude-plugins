#!/usr/bin/env bash
# Checks scripts/successor start (a session in Konsole gets its successor in a new tab of its window;
# elsewhere an IDE window gets the first try; the background start is the fallback) and the handoff
# instruction from scripts/watch.sh, against a stand-in claude, Konsole and IDE.
# Run: bash plugins/session-successor/tests/test-successor.sh (about 10 s).
root=$(cd "$(dirname "$0")/.." && pwd); fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# Run from Konsole, these tests must not reach the real one.
unset KONSOLE_VERSION KONSOLE_DBUS_SERVICE KONSOLE_DBUS_WINDOW KONSOLE_DBUS_SESSION

# Stand-in for the claude CLI. Each call is logged to $FAKE_LOG. "--bg ..." stands for starting the
# background session: from then on "agents --json" lists app-2 with pid 7777; before that, nothing.
# "--effort ..." stands for an ordinary session in a tab: its folder and first message go to $FAKE_TAB.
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
  --effort) pwd > "$FAKE_TAB/folder"; printf '%s\n' "${!#}" > "$FAKE_TAB/message.part"; mv "$FAKE_TAB/message.part" "$FAKE_TAB/message" ;;
  *) exit 1 ;;
esac
EOF

# Stand-in for Konsole on the session bus: the old session's tab is /Sessions/3, in /Windows/2 of :1.7;
# another window holds tabs 1 and 13. Loading a layout runs its command in its folder, as the new tab's
# shell would. $FAKE_KONSOLE changes that: elsewhere (the tab is another terminal than the session's),
# closed (the window is gone), late (the tab's shell doesn't get to the command in time), mute (the tab
# starts but the answer is lost). $FAKE_FRONT is the tab in front, the old session's own unless it says so,
# and $FAKE_ACTIVE says whether the user is in Konsole right now.
cat > "$tmp/bin/dbus-send" <<'EOF'
#!/bin/bash
. "$FAKE_ROOT/scripts/json.sh"
printf '%s\n' "$*" >> "$FAKE_TAB/bus"
case "$*" in
  *" --dest=:1.7 /Sessions/3 org.kde.konsole.Session.processId")
    if [ "$FAKE_KONSOLE" = elsewhere ]; then printf '   int32 1'; else printf '   int32 %s' "$(cat "$FAKE_TAB/shell")"; fi ;;
  *" --dest=:1.7 /Windows org.freedesktop.DBus.Introspectable.Introspect") printf '   <node>\n  <node name="1"/>\n  <node name="2"/>\n</node>\n' ;;
  *" --dest=:1.7 /Windows/1 org.kde.konsole.Window.sessionList") printf '   array [\n      1      13   ]\n' ;;
  *" --dest=:1.7 /Windows/2 org.kde.konsole.Window.sessionList") printf '   array [\n      2      3   ]\n' ;;
  *" --dest=:1.7 /konsole org.freedesktop.DBus.Introspectable.Introspect") printf '   <node>\n  <node name="MainWindow_1"/>\n  <node name="MainWindow_2"/>\n</node>\n' ;;
  *" /konsole/MainWindow_1 org.freedesktop.DBus.Properties.Get string:org.qtproject.Qt.QWidget string:isActiveWindow") printf '   variant       boolean false' ;;
  *" /konsole/MainWindow_2 org.freedesktop.DBus.Properties.Get string:org.qtproject.Qt.QWidget string:isActiveWindow") printf '   variant       boolean %s' "$FAKE_ACTIVE" ;;
  *" --dest=:1.7 /Windows/2 org.kde.konsole.Window.currentSession") printf '   int32 %s' "$FAKE_FRONT" ;;
  *" --dest=:1.7 /Windows/2 org.kde.konsole.Window.setCurrentSession int32:"*) ;;
  *" --dest=:1.7 /Windows/2 org.kde.konsole.Window.loadLayout string:"*)
    [ "$FAKE_KONSOLE" != closed ] || { echo "Error org.freedesktop.DBus.Error.UnknownObject: No such object path" >&2; exit 1; }
    file=${!#}; layout=$(cat "${file#string:}")
    json_str "$layout" Command > "$FAKE_TAB/command"
    [ "$FAKE_KONSOLE" != late ] || exit 0
    (cd "$(json_str "$layout" WorkingDirectory)" && exec bash "$FAKE_TAB/command") > "$FAKE_TAB/out" 2>&1 < /dev/null &
    [ "$FAKE_KONSOLE" != mute ] || { wait; exit 1; } ;;
  *) echo "Error org.freedesktop.DBus.Error.ServiceUnknown" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/claude" "$tmp/bin/dbus-send"

n=0
newcase() { # a fresh HOME, project folder $R and handoff; $I is the inbox, $S the start file
  n=$((n + 1)); c="$tmp/case$n"; R="$c/repo"; mkdir -p "$c/home" "$c/tab" "$R"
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
  local command run
  run=(env HOME="$c/home" PATH="$tmp/bin:$PATH" FAKE_LOG="$c/log" FAKE_STARTED="$c/started" FAKE_CWD="$R"
    FAKE_ROOT="$root" FAKE_TAB="$c/tab" FAKE_KONSOLE= FAKE_ACTIVE=true FAKE_FRONT=3 SUCCESSOR_IDE_WAIT="${WAIT:-3}" "$@"
    bash "$root/scripts/successor" start --name app-2 --from app --cwd "$R" --prompt "$c/handoff.md")
  if [ -n "${TERMINAL:-}" ]; then # as in Claude Code: the session has a terminal, the shell its commands run in has none
    printf -v command '%q ' "${run[@]}"
    SHELL=/bin/bash script -qec "echo \$\$ > '$c/tab/shell'; setsid --wait $command > '$c/out' 2> '$c/err'" /dev/null < /dev/null > /dev/null
  else
    "${run[@]}" > "$c/out" 2> "$c/err"
  fi
  st=$?
  [ -z "${idepid:-}" ] || { kill "$idepid"; wait "$idepid"; } 2>/dev/null; idepid=
}
in_konsole() { # in_konsole [VAR=value ...] : start, from a session in the stand-in Konsole's tab
  TERMINAL=yes start KONSOLE_VERSION=251203 KONSOLE_DBUS_SERVICE=:1.7 KONSOLE_DBUS_SESSION=/Sessions/3 "$@"
}
tab_started() { # waits for the session in the tab, which starts just after the old session has ended
  local _; for _ in $(seq 30); do [ -e "$c/tab/message" ] && return 0; sleep 0.1; done; return 1
}
last_line() { tail -n 1 "$c/out"; }
first_message() { # what the successor must receive: the fixed opening, the handoff, the fixed closing
  printf '%s\n\n%s\n\n%s\n' \
    'You are app-2. The previous session, app, ran out of context, so it wrote this handoff and stopped. Everything you need to continue the task is below. If something is waiting on the user, deal with it first, then continue from "Next".' \
    "$(cat "$c/handoff.md")" \
    'Before editing, run `git status` and the check command. If the repo differs from this note, trust the repo.'
}

# --- a session in Konsole: its successor opens in a new tab of the same window --------------------

if script --version 2>/dev/null | grep -q util-linux && command -v setsid > /dev/null; then

# Konsole's window variable names the window the tab was opened in; this tab was moved since.
newcase; R="$c/it's a \"repo\" \\ here"; mkdir -p "$R"; ide; in_konsole KONSOLE_DBUS_WINDOW=/Windows/1
check "K1 a session in Konsole gets its successor in a new tab of the window it is in" \
  '[ "$st" -eq 0 ] && [ "$(last_line)" = "Handed off to app-2 (new tab in Konsole)" ] && grep -qF -- "--dest=:1.7 /Windows/2 org.kde.konsole.Window.loadLayout" "$c/tab/bus"'
check "K1 the tab starts an ordinary session at max effort in the old session's folder" \
  'tab_started && grep -qF -- "--effort max -n app-2 You are app-2." "$c/log" && [ "$(cat "$c/tab/folder")" = "$R" ]'
check "K1 the first message arrives byte for byte, shell characters included" 'cmp -s <(first_message) "$c/tab/message"'
check "K1 the new tab carries the successor's name" '[ "$(cat "$c/tab/out")" = $'"'"'\e]30;app-2\a'"'"' ]'
check "K1 nothing starts in the background, an open IDE window isn't asked and the inbox is left empty" \
  '! grep -q -- "--bg" "$c/log" && [ ! -e "$c/claimed" ] && [ -z "$(ls -A "$I")" ]'
check "K1 the new tab stays in front, where the old session's tab was" '! grep -q setCurrentSession "$c/tab/bus"'

newcase; WAIT=1 in_konsole FAKE_FRONT=2
check "K8 while the user types in another tab, a handoff leaves that tab in front" \
  '[ "$(last_line)" = "Handed off to app-2 (new tab in Konsole)" ] && [[ $(tail -n 1 "$c/tab/bus") == *" /Windows/2 org.kde.konsole.Window.setCurrentSession int32:2" ]]'

newcase; WAIT=1 in_konsole FAKE_ACTIVE=false FAKE_FRONT=2
check "K9 while the user is away from Konsole, the newest successor's tab stays in front" \
  '[ "$(last_line)" = "Handed off to app-2 (new tab in Konsole)" ] && ! grep -q setCurrentSession "$c/tab/bus"'

newcase; WAIT=1 in_konsole
check "K7 a successor's own tab, which Konsole gives no window variable, gets its successor in Konsole too" \
  '[ "$(last_line)" = "Handed off to app-2 (new tab in Konsole)" ] && grep -qF -- "/Windows/2 org.kde.konsole.Window.loadLayout" "$c/tab/bus"'

newcase; ide; in_konsole FAKE_KONSOLE=elsewhere
check "K2 a session in another terminal that only inherited Konsole's variables goes to the IDE" \
  '[ "$(last_line)" = "Handed off to app-2 (new terminal tab in your IDE)" ] && ! grep -q loadLayout "$c/tab/bus"'

newcase; WAIT=1 in_konsole KONSOLE_VERSION=250403
check "K3 a Konsole older than 25.08, which would open an empty tab, isn't asked" \
  '[ "$(last_line)" = "Handed off to app-2 (claude attach app-2)" ] && [ ! -e "$c/tab/bus" ]'

newcase; WAIT=1 in_konsole FAKE_KONSOLE=closed
check "K4 with its Konsole window gone the successor starts in the background and the note is withdrawn" \
  '[ "$(last_line)" = "Handed off to app-2 (claude attach app-2)" ] && grep -q -- "--bg" "$c/log" && [ "$(ls -A "$I")" = app-2.json ]'

newcase; WAIT=1 in_konsole FAKE_KONSOLE=late
check "K5 a tab that doesn't start in time is given up and the successor starts in the background" \
  '[ "$(last_line)" = "Handed off to app-2 (claude attach app-2)" ] && [ "$(ls -A "$I")" = app-2.json ]'
env HOME="$c/home" PATH="$tmp/bin:$PATH" FAKE_LOG="$c/log" FAKE_TAB="$c/tab" bash "$c/tab/command" 2> /dev/null
check "K5 when that tab gets there after all, it doesn't start a second successor" \
  '[ -s "$c/tab/command" ] && [ ! -e "$c/tab/message" ] && [ "$(grep -c -- "-n app-2" "$c/log")" -eq 1 ]'

newcase; WAIT=1 in_konsole FAKE_KONSOLE=mute
check "K6 a tab that started although Konsole's answer got lost still counts: no second successor" \
  '[ "$(last_line)" = "Handed off to app-2 (new tab in Konsole)" ] && ! grep -q -- "--bg" "$c/log"'

else echo "skip K1-K9: they need util-linux's script and setsid"; fi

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
