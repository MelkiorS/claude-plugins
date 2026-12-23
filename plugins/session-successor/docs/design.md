# session-successor — design notes

Why the parts are built the way they are. Every fact below was checked against a live system
(Claude Code 2.1.318, WebStorm 2026.2.3, Linux) while building it.

## Goal

A Claude Code session that runs low on context hands its work to a fresh session **with no action
from the user**: it writes a handoff prompt, starts its successor, tells its peer sessions the new
name, and the successor appears in a new terminal tab as an ordinary session (so it runs in Code Mode
like the session it replaces): next to the old session when that runs in Konsole, else in an IDE window
open on the project. With neither it starts in the background. The old session stays open, read-only.

Anti-goals: anything on the machine able to make the IDE run an arbitrary command; a handoff that
cuts work mid-step without saying so; two successors for one session; a silent failure (with no tab
to take it, the successor starts in the background and the old session prints `claude attach <name>`).

## Parts

```
Claude Code plugin (plugins/session-successor)
  hooks/hooks.json      UserPromptSubmit + PostToolUse → scripts/watch.sh
                        StopFailure (rate_limit) → scripts/limit-stop.sh
  scripts/watch.sh      measures context; below the threshold injects the handoff instruction, once
  scripts/successor     `name`: the successor's name · `start`: a new tab in Konsole, or the launch
                        note for the IDE, or claude --bg + the attach note when no tab takes it
  scripts/limit-stop.sh a turn ended on a usage limit: reads the reset time, starts one waiter
  scripts/limit-resume  the waiter: after the reset, sends a background session one continue prompt

JetBrains plugin (jetbrains/session-successor)
  InboxWatcher.kt       per project window: polls the inbox each second, opens the terminal tab
  Notes.kt              what a note may carry, and the command a launch note gets

Shared state: ~/.claude/session-successor/{inbox,prompts,warned,active,limits}/
```

## Decisions

**Measuring context from the transcript.** Hooks receive no context figures, and a plugin cannot
set a statusline (plugin `settings` honours only `agent` and `subagentStatusLine`). So `watch.sh`
reads the last main-thread request in the transcript: `input + cache_read + cache_creation` tokens
÷ the context window. On 10 live sessions this matched the statusline's `remaining_percentage`
to within 1 point. The window size is not in the transcript, hence the `context_window` setting.

**Once per session, never in subagents.** A marker in `warned/<session_id>` stops repeats; hook
input with an `agent_id` is a subagent and is skipped.

**The instruction.** Returned as `hookSpecificOutput.additionalContext`, so it lands in the
session's context on its next prompt or tool call. The session itself picks the logical stopping
point and writes the handoff; the hook only tells it what to produce and where.

**The handoff covers only how to continue the task.** The hook gives the session a fixed template:
what the task is about and when it's done; the state (git and standing rules, docs, progress,
baseline numbers, the check command, the half-done step, the user's unanswered message); the next
steps with commands and expected results; what the session learned (traps, failed approaches,
decisions with their reasons); and where to look, with the old transcript's path filled in by the
hook. Lines that don't apply are dropped, not filled with guesses. Research on compaction and on
human handoffs agrees on what gets lost: constraints and how-to-work rules, half-done or temporary
state, failed approaches and the reasons behind decisions (e.g. arXiv 2610.31778 and 2608.11242;
the I-PASS and HSE shift-handover studies), so the template asks for each by name.
`successor start` wraps the handoff in a fixed opening (who the successor is, why it's taking over,
deal with anything waiting on the user first) and a closing line (check `git status` and the check
command; if the repo differs, trust the repo). Fixed text needs no explanation from the old
session, so the first message makes sense even when the old session created no files of its own.

**Plugins load at session start.** A plugin installed or updated mid-session never reaches sessions
already running: probed by a marker in the hook, it ran in a session started after the install and
never in one started before (`claude plugin update` also says "restart required"). Hook *scripts*,
by contrast, are re-read on every run. Hook runs that print nothing leave no trace in the
transcript, so the hook marks each session it runs in: `active/<session_id>`. That tells a user
which sessions are watched, and lets another handoff mechanism stand down exactly where this one
runs.

**Names.** A name the user set (`-n`, `/rename`) is stored in the transcript as a `custom-title`
record; auto names only ever appear as `ai-title` records, which change over time. So: custom title
→ strip decoration (`✳ name` → `name`), then `name-2`, or `name-N+1` if it already ends in a number;
no custom title → `<folder>[-<branch>]-1`. Names already in `claude agents` are skipped.

**Starting the successor.** A terminal tab gets the first try, in Konsole for a session that runs there
(see "A tab in Konsole") and otherwise in an IDE window, because Claude Code keeps Code Mode off in
background sessions. Checked on 2.1.346 (2026-12-15): a new `claude --bg` session shows "Code Mode
(experimental) isn't available: for now it doesn't work in new background jobs or in teammates'
panes", while `claude --effort max -n <name>` in a terminal, with Code Mode on only in the user's
settings, shows "Code Mode (experimental) is on"; a first message passed as `"$(cat <file>)"` reached
that session byte for byte, and its turn called `REPL`. So `successor start` writes the whole first
message to `prompts/<name>.start.md` and drops `inbox/<name>.launch` (`{"name","cwd","effort"}`,
written to a temp file and renamed, after clearing any `<name>.claimed` marker an earlier start left).
It checks every 0.2 s for 10 s whether the note is gone, then runs `rm` on it. A window claims the note
by renaming it to `<name>.claimed`, and withdrawing is one unlink, so only one of the two can happen. A
successful `rm` means no window took it. A `.claimed` marker means one did: `successor start` removes
the marker and the old session ends with "Handed off to <name> (new terminal tab in your IDE)". A note
that is simply gone was dropped by a window (stale, or unreadable to that version), so no tab is
coming. In the first and last cases the successor starts as before 0.4.0, with
`claude --bg --effort <effort> -n <name> "<first message>"` in the old session's folder and the
`.json` attach note ("Handed off to <name> (claude attach <name>)"). `--bg` refuses folders Claude
hasn't been trusted in; the old session's folder already is. The successor reports
`"effort":"max"` on every request. The `.launch` extension keeps the 0.1.x IDE plugin, which reads
only `*.json`, from acting on a note it can't start.

**Editing in place.** A `--bg` session can't edit files in a git checkout until it enters a
worktree (Claude Code's `worktree.bgIsolation` guard). The guard protects a checkout that an
interactive session is still working in; a successor takes over from a session that has stopped,
so the plugin passes `--settings '{"worktree":{"bgIsolation":"none"}}'` (option `worktree_guard`,
default `off`). Per-session, not per-repo: other background sessions keep the guard, and no repo's
`.claude/settings.json` is touched. Verified 2026-11-09: a `--bg` session without the flag got the
refusal; one with it wrote its file. A successor started in a tab is an ordinary session, which the
guard doesn't cover.

**A drop folder, not a network endpoint.** The IDE plugin takes orders from files in
`~/.claude/session-successor/inbox/` (mode 700). An HTTP handler on the IDE's built-in server would
be reachable by any local process and possibly by web pages. A note names a session
(`[A-Za-z0-9._-]{1,64}`) and, for a launch, an effort from a fixed list (`Notes.kt`). The commands are
fixed in the plugin: `claude attach <name>`, and `claude --effort <effort> -n <name> "$(cat
"$HOME/.claude/session-successor/prompts/<name>.start.md")"`. The first message never passes through
the IDE: the user's shell reads it from the start file, so its `$`, backticks and quotes stay text. A
process that can write the inbox can make a tab start a session with a prompt of its choosing, but
only the user's own processes can write there, and they could run `claude` themselves.

**Routing.** Every project window polls the inbox; only the window whose project root contains the
note's `cwd` acts (path-component prefix, so `app` doesn't swallow `app-2`). It
claims an attach note by deleting it and a launch note by renaming it, before opening the tab, so
the tab opens once. An attach tab opens at the project root. A launch tab opens in the note's `cwd`,
the old session's own folder, which may sit below the root (a subfolder, or a Claude Code worktree
under `.claude/worktrees/`): a fresh session's folder decides its git checkout, its CLAUDE.md and its
settings. The rules a launch note must pass are in `Notes.kt` (`decideLaunch`), unit-tested.

**Stale notes.** A note can outlive its session: the IDE was closed, the session was stopped, the
machine rebooted. The note carries the successor's `pid` (from `claude agents --json`); the IDE
opens the tab only if that process is alive **and** started before the note was written, since a
later start means a recycled pid. A background session's pid is a pre-started `claude bg-spare`
process that it claims, so its start time can be well before the handoff, which is fine. Idle
background sessions keep their process; stopping one ends it. A launch note has no pid:
`successor start` withdraws an unclaimed one after its wait, so one older than 60 s outlived a start
that died, and every window deletes it without opening a tab. A `.claimed` marker that old outlived
its start too, and goes the same way.

**A tab in Konsole.** Added in 0.5.0 and checked against Konsole 25.12.3. A session that runs in Konsole
gets its successor in a new tab of the same window, even with an IDE window open on the project: the
work stays where it was. `successor start` writes a tab layout to `inbox/<name>.konsole` and has Konsole
load it (`org.kde.konsole.Window.loadLayout` over D-Bus): one shell in the old session's folder with a
command typed into it, which is how the IDE plugin starts a successor too. The layout is also the note
to claim: its command is `mv <name>.konsole <name>.claimed && claude --effort <effort> -n <name> "$(cat
…)"`, and `successor start` waits for the claim and withdraws the note exactly as it does for a launch
note. So a tab that gets there after the wait starts nothing, and a tab that did start counts even when
Konsole's answer was lost. Layouts carry a folder and a command since Konsole 25.08; an older one would
open an empty tab, so it isn't asked (`KONSOLE_VERSION`). The IDE plugin acts only on `.json`, `.launch`
and `.claimed` files, so it leaves this note alone.

- *Does the session run there?* Konsole's variables alone don't say so: an IDE or tmux started from
  Konsole hands them on to its own terminals. So the tab they name (`KONSOLE_DBUS_SESSION`) must have
  the session's own terminal: `ps` on the tab's `processId` against `ps` on the session. The shell Claude
  Code runs commands in has no terminal, so its parents are asked in turn, up to the `claude` process.
- *Which window?* The one whose `sessionList` holds the tab. `KONSOLE_DBUS_WINDOW` can't be used:
  Konsole doesn't set it in a tab opened from a layout, so a successor started this way lacks it, and
  its own handoff would miss Konsole; and in a tab moved to another window it names the old one. Both
  were seen live.
- *What is the tab called?* The successor's name, as in the IDE. Konsole's default is `folder : program`, the
  same for every session in a project. Between the claim and `claude` the command prints Konsole's escape code
  30 (`\033]30;<name>\007`), which sets the tab's title format; the window title Claude Code sets later leaves
  it alone. Added in 0.5.1. A later `/rename` doesn't change it.
- *Which tab is in front?* Konsole brings the new one to the front. When one of its windows is active
  and another tab than the old session's is in front, the user may be typing there, so that tab is put
  back at once. With no Konsole window active the new tab stays, so after a night of handoffs the newest
  session is the one in view. `currentSession` can't decide that alone: it follows the keyboard focus, so
  it is out of date until a window is active again.

**The IDE's terminal tab.** `TerminalToolWindowTabsManager.getInstance(project).createTabBuilder()
.workingDirectory(root).tabName(name).requestFocus(false).createTab()`, then
`tab.view.createSendTextBuilder().shouldExecute().send(command)`: the user's normal shell prompt,
then the command. The builder can also start a process without a shell (`shellCommand`), but the
IDE's own environment lacks what the user's shell sets up (on the author's machine, nvm's folder,
where MCP servers live), so the command goes through the shell, as a user would type it. These come
from the terminal plugin's newer frontend module, hence `sinceBuild = 262` (2026.2).

## Continuing after a usage limit

Added in 0.3.0; since 0.3.1 the session wakes itself (see "Waking the session"). Every fact in this
section was checked against Claude Code 2.1.327 and 2.1.328 on Linux, with throwaway background
sessions.

**The gap.** Since 2.1.234 an interactive session that stops at a claude.ai usage limit waits and
continues by itself after the reset. Claude Code's docs list where that wait is never offered:
"Background sessions and `-p` runs". A successor that starts in the background is a background
session, so one that stops at a limit stays stopped until someone types into it. In 45 days of the author's own
transcripts, interactive sessions still stopped at the reset continued by themselves 8 times out of
9; background sessions 0 times out of 8, and five of those sat for 6 to 14 hours.

**Goal.** A background session that stops at a usage limit carries on by itself just after the limit
resets, the way an interactive one does. Anti-goals: a second "continue" in a session that already
moved on; an endless chain of automatic continues; touching interactive sessions, which Claude Code
already handles; a silent failure (every decision goes to `limits/log`).

**How it works.**

1. A turn ends on a usage limit, and Claude Code runs the plugin's `StopFailure` hook (matcher
   `rate_limit`): `scripts/limit-stop.sh`.
2. The hook takes the reset time from the transcript and hands over to the waiter,
   `scripts/limit-resume`, in its own process. Claude Code runs this hook in the background
   (`asyncRewake`), so the wait blocks nothing.
3. The waiter checks at once that the session is a running background session, then sleeps until 90
   seconds after the reset.
4. It checks that the session is still stopped at that limit and exits with status 2, printing the
   text Claude Code itself uses: "Your claude.ai usage limit has reset. Continue the task you were
   working on when the limit was reached; do not repeat work that is already complete." Claude Code
   then wakes the session's model with that text.

**The trigger is `StopFailure`.** It "runs instead of Stop when the turn ends due to an API error",
and its matcher filters on the error type. In background sessions the hook ran for `rate_limit` (a
fake local API answering 429) and for `model_not_found`. The error name the hook receives equals the
`error` field on the transcript's error line (3 of 3), and that field is `rate_limit` on all 75
usage-limit stops in the transcripts above.

**The reset time comes from the transcript.** The hook input carries only the rendered message
("… resets 5:20pm (Area/City)"). The transcript's error line carries the same moment as epoch seconds,
`"quotaLimits":{…,"resetsAt":1794889200,…}`, on the real stops inspected. The hook reads the last
main-thread assistant line: it must be an API error with `"error":"rate_limit"` and a `resetsAt`. A
429 that is not a plan limit has no `resetsAt` and starts nothing. Neither does a session that isn't
signed in with a claude.ai subscription: it records no `quotaLimits`.

**The stop's line arrives after the hook starts.** In a background session the error line was not in
the transcript yet when `StopFailure` started (3 stops out of 3). It landed 80 to 90 ms later on the
two stops that were timed, and its `timestamp` was from about 0.1 s before the hook started. Until it
lands, the last line is whatever came
before, and that can be an older limit stop, for instance when the turn after a continue prompt fails
at once. So the hook takes only a line written in the 30 seconds before it started, waits up to 5
seconds for one, and logs it when none appears. 30 stays below the 90-second margin: the stop before
a continue prompt is always older than that.

**The hook waits in the background.** `asyncRewake` makes Claude Code run the hook in the background
and wake the model when it exits with status 2, handing the model the hook's stderr. Its `timeout`,
25 hours in `hooks.json`, covers the longest wait: 24 hours plus the margin. Claude Code runs the hook
in the session's own folder, in a session of its own. The hook makes no `claude` call itself; the
waiter's first act is the kind check, so in an interactive session it exits within a second or two.
Every outcome other than the wake exits with status 0, and bad arguments with 1, never 2: status 2
would wake the session.

**Background sessions only, every one of them.** `claude agents --json` is the supported way to read
session state from outside. The waiter needs the entry with this `sessionId` to say
`"kind":"background"` and to have a `pid`. Interactive sessions are left to Claude Code's own wait,
so nothing is sent twice. A background session you started by hand is covered just like a successor.

**Except a session that handed off.** Its successor carries the task now, so "continue the task" in
the old session could redo that work in the same checkout. When `watch.sh` asks a session to hand
off, it notes the successor's name in `warned/<session-id>`; once a session by that name exists, the
waiter leaves the old session stopped. A session that hit the limit halfway through its handoff, with
no successor started yet, still gets its continue, so it can finish the handoff.

**Waking the session: the hook's own exit status, not `claude --resume`.** 0.3.0 handed the prompt over
with `claude --resume <session-id> "<prompt>"` under a pseudo-terminal (`script`). That breaks
whenever Claude Code updates itself. An update restarts the background service (the daemon), while a
running session keeps its old build, and `claude --resume` then refuses from either side: the new
build says the session "runs a different Claude Code build", the old one that "its background
service runs a different Claude Code version". Updates landed on 6 of 10 days on the author's
machine, so most sessions that run for hours meet one; the first real stop after 0.3.0 shipped did.
With `asyncRewake` the whole wake stays inside the session's own process. Claude Code queues the
hook's text as a task notification ("Stop hook feedback"), the same path a finished background task
takes, and the session runs it as its next turn. Nothing outside the session sends anything, so no
build has to match anything. The model sees the text after a fixed prefix: `Stop hook blocking error
from command "StopFailure:rate_limit": Your claude.ai usage limit has reset. …`.

**One waiter per session, for its latest limit.** `limits/<session-id>.pid` holds the waiter's pid
and the reset it waits for. The hook starts nothing when a live waiter already waits for the same
reset, so repeated stops at one limit (background tasks waking the session) cost nothing: that one
waiter covers them all. A stop at a different limit starts a new waiter, and the old one, finding
another pid in the file, exits.

**Still stopped?** At the reset the waiter wakes the session only if it is still a running, idle
background session whose latest turn ended on this same limit: the transcript's last main-thread
assistant line is a usage-limit stop with the reset the waiter waits for. If you, a peer message or a
finished background task got the session going, that line is a reply or a different stop, and the
waiter does nothing. A session that woke up only to hit the same limit again is still stopped there,
so it still gets its continue. Claude Code's own interactive continue arrives about 70 to 80 seconds
after the reset; waiting 90 means that if a later version covers background sessions too, it gets
there first and this waiter stands down.

**The same limits Claude Code sets itself.** No wait when the reset is more than 24 hours away (a
weekly limit). At most three automatic continues in a row: the waiter counts its own wakes
(`limits/<session-id>.sent`) since the transcript's last typed prompt and stops at three. Should
transcripts stop marking typed prompts, the count never resets and the cap becomes three per session:
it fails closed.

**Sleep.** The waiter compares wall-clock time every 30 seconds, so after the machine sleeps through
the reset it continues within 30 seconds of waking. Claude Code's interactive wait asks for Enter
after a long sleep; a background session has nobody at its prompt, so this one doesn't ask.

**Approaches considered.**

- *Hook, waiter, wake* (built): no long-running service, nothing sent from outside the session, and
  each part can be checked by itself.
- *`claude --resume` under a pseudo-terminal* (0.3.0): it can't reach a session started before a
  Claude Code update; see "Waking the session".
- *Stop the session and resume it on the current build*: once `claude stop <short id>` has really
  stopped it, `claude --bg --resume <session-id> "<prompt>"` continues it in the background. But the
  resumed session drops its launch flags (model, `--settings`, `--effort`), so a successor would lose
  `"bgIsolation":"none"` and stop editing in place, and stopping kills the session's background tasks.
- *Typing the prompt through `claude attach`*: it reaches any build, but it depends on how the screen
  is drawn (an empty input box against an unsent draft) and types into whatever is there.
- *`CLAUDE_CODE_RETRY_WATCHDOG=1` for successors*, Claude Code's unattended mode, in which the
  request itself waits for the reset. It works for a plain plan limit: with a 70-second reset the
  request waited and retried, and the variable reaches a background session through
  `--settings '{"env":{…}}'`. But the client refuses to wait when the 429 names a spend limit: with
  the header `anthropic-ratelimit-unified-overage-disabled-reason: org_level_disabled_until` the same
  request failed after 1 second, and the client's code treats `org_spend_cap_reached` the same way.
  An account whose usage credits are capped gets that reason on every stop, so this cannot be the
  mechanism.
- *A supervisor polling `claude agents --json`*: it would also cover sessions whose hook never ran,
  at the price of a long-running service, which this plugin has avoided so far. It stays the fallback
  if hooks prove unreliable.
- *Interactive successors* (rejected until 0.4.0): they die with their terminal tab or the IDE, where
  a background session survives both. 0.4.0 accepts that for successors an IDE window starts, because
  Claude Code keeps Code Mode off in background sessions; `claude --resume` brings a closed one back,
  and an interactive session gets Claude Code's own wait at a usage limit. Without an IDE window,
  successors still start in the background.

## Dead ends

- The JetBrains MCP server's `execute_terminal_command` opens tabs, but runs commands with pipes,
  not a TTY (`tty` → "not a tty"), and typing in those tabs never reaches the command.
- Synthesising Ctrl+Shift+T: blocked on Wayland without `ydotool`/uinput, and it would type into
  whatever window has focus.
- Konsole's `runCommand` and `sendText` (D-Bus): refused with "Security sensitive DBus API is disabled in
  the settings" unless the user turns them on. `konsole --new-tab` opens a separate window unless "Run all
  Konsole windows in a single process" is on. The same command line sent to the running Konsole
  (`org.kde.KDBusService.CommandLine`) does open a tab, but in that process's last window, which need not
  be the session's.
- Restarting a session with a prompt after `claude stop <session-id>`: `claude stop` wants the short
  id or the name. Given the full session id it answers "No session matching" and the session keeps
  running, so `claude --bg --resume <session-id> "<prompt>"` then makes a copy with a new id, as its
  help says it does for a running session.
- `claude --resume <session-id> "<prompt>"` into a session started before a Claude Code update:
  refused by the new build and by the session's own one alike (see "Waking the session").

## Testing notes

- Environment variables don't reach the hooks of a `--bg` session (it is started by Claude's
  background service, not your shell), and `CLAUDE_PLUGIN_OPTION_*` come only from the plugin's
  saved settings. To test a handoff quickly, run a copy of the plugin with a high default threshold:
  `sed -i 's/THRESHOLD:-20/THRESHOLD:-99/' <copy>/scripts/watch.sh`, then
  `claude --bg -n test --plugin-dir <copy> "<a prompt that runs one tool>"`.
- From the repo root, `claude plugin validate .` and `claude plugin validate plugins/session-successor`
  check the manifests.
- `bash plugins/session-successor/tests/test-successor.sh` (about 10 s) runs `successor start` against a
  stand-in `claude`, Konsole and IDE. The Konsole cases give the session a pseudo-terminal (`script`) and
  the shell its command runs in none, as Claude Code does.
- A real Konsole without a visible window, on a bus of its own: `QT_QPA_PLATFORM=offscreen
  dbus-run-session -- konsole -e <script>`, with `HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME` and
  `XDG_STATE_HOME` in a temporary folder and a stand-in `claude` first on the `PATH` of its `.bashrc`. That
  run, not the stand-in, showed that a tab opened from a layout has no `KONSOLE_DBUS_WINDOW`.
- `bash plugins/session-successor/tests/test-limit-resume.sh` (about 40 s) runs `limit-stop.sh` and
  `limit-resume` against a fake `claude` and sample transcripts, each alone and the hook into the
  waiter, plus the successor name `watch.sh` notes for the waiter and the `asyncRewake` declaration in
  `hooks.json`. A wake is status 2 with exactly the continue text on stderr; anything else must exit 0
  with nothing on stderr. The waiter's timings are shortened there with `LIMIT_RESUME_MARGIN` and
  `LIMIT_RESUME_POLL` (seconds); nothing else should set them.
- Live sessions that cost nothing: `claude --bg --model <a name that doesn't exist> …` ends its first
  turn with `model_not_found` before any tokens are used, which is enough to exercise hooks and
  prompt delivery. For a real `rate_limit` stop, point a session at a fake local API through
  `--settings '{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:<port>","ANTHROPIC_AUTH_TOKEN":"dummy"}}'`
  and have it answer 429 with the `anthropic-ratelimit-unified-*` headers.
- The whole chain, live: copy the plugin, set its `StopFailure` matcher to `model_not_found`, and
  start a session on a nonexistent model with `--plugin-dir <copy>` and
  `--settings '{"env":{"LIMIT_RESUME_MARGIN":"5"}}'` (settings `env` does reach hooks). As soon as its
  error line lands, append a fresh limit line to its transcript: the hook is still looking for one. On
  2.1.328 the hook waited, woke the session, and the session ran the continue prompt as its next turn.
- Not checked: the hook on a real subscriber limit stop (the transcript shape comes from real stops,
  the hook was exercised with the fake API), and macOS.
