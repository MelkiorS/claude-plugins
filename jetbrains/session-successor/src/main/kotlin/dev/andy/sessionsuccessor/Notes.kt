package dev.andy.sessionsuccessor

import java.nio.file.Files
import java.nio.file.InvalidPathException
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.time.Duration
import java.time.Instant

// The notes successor start (the Claude Code plugin) leaves in ~/.claude/session-successor/inbox, each
// one line of flat JSON:
//   <name>.json    {"name","cwd","pid"}     a successor already running in the background: attach to it
//   <name>.launch  {"name","cwd","effort"}  a successor to start in the tab, as an ordinary session

internal val SAFE_NAME = Regex("^[A-Za-z0-9._-]{1,64}$")
internal val EFFORTS = setOf("low", "medium", "high", "xhigh", "max")

// successor start withdraws a launch note that no window claims within about 10 s.
private val LAUNCH_NOTE_MAX_AGE: Duration = Duration.ofSeconds(60)

internal data class LaunchNote(val name: String, val cwd: String, val effort: String)

/** The note's fields, or null when one is missing or the name or effort could change what the command does. */
internal fun parseLaunchNote(json: String): LaunchNote? {
    val name = jsonField(json, "name")?.takeIf { SAFE_NAME.matches(it) } ?: return null
    val cwd = jsonField(json, "cwd") ?: return null
    val effort = jsonField(json, "effort")?.takeIf { it in EFFORTS } ?: return null
    return LaunchNote(name, cwd, effort)
}

/**
 * The command typed into the new tab. Only the checked name and effort go into this fixed text; the
 * user's shell reads the first message from the file successor start wrote, so it arrives unchanged.
 */
internal fun launchCommand(note: LaunchNote): String =
    "claude --effort ${note.effort} -n ${note.name} \"\$(cat \"\$HOME/.claude/session-successor/prompts/${note.name}.start.md\")\""

/** A launch note this old outlived the successor start that wrote it: nobody is waiting for it. */
internal fun isStaleLaunch(writtenAt: Instant, now: Instant): Boolean =
    Duration.between(writtenAt, now) > LAUNCH_NOTE_MAX_AGE

/** What a window does with a launch note. */
internal sealed interface LaunchDecision {
    /** Stale or bad: delete it. successor start then starts the successor in the background. */
    data object Discard : LaunchDecision

    /** Another project's note: leave it for that project's window. */
    data object Leave : LaunchDecision

    /** This project's note: claim it, then start the session in [dir], the old session's own folder. */
    data class Start(val dir: Path, val name: String, val command: String) : LaunchDecision
}

/** [base] is this window's normalized project root; a session's folder may sit below it, e.g. a worktree. */
internal fun decideLaunch(json: String, writtenAt: Instant, now: Instant, base: Path): LaunchDecision {
    if (isStaleLaunch(writtenAt, now)) return LaunchDecision.Discard
    val note = parseLaunchNote(json) ?: return LaunchDecision.Discard
    val dir = try {
        Path.of(note.cwd).normalize()
    } catch (_: InvalidPathException) {
        return LaunchDecision.Discard
    }
    if (!dir.startsWith(base)) return LaunchDecision.Leave
    return LaunchDecision.Start(dir, note.name, launchCommand(note))
}

/**
 * Claims the note by renaming <name>.launch to <name>.claimed. successor start, waiting on the other
 * side, reads that marker as "a tab is on its way" and a note that merely vanished as "dropped".
 * False when the note is gone already: another window took it, or successor start withdrew it.
 */
internal fun claimLaunch(note: Path): Boolean = try {
    val marker = note.resolveSibling(note.fileName.toString().removeSuffix(".launch") + ".claimed")
    Files.move(note, marker, StandardCopyOption.ATOMIC_MOVE)
    true
} catch (_: NoSuchFileException) {
    false
}

// Minimal parsing of the flat notes successor start writes.
internal fun jsonField(json: String, key: String): String? =
    Regex("\"$key\"\\s*:\\s*\"([^\"]*)\"").find(json)?.groupValues?.get(1)

internal fun jsonNumber(json: String, key: String): Long? =
    Regex("\"$key\"\\s*:\\s*(\\d+)").find(json)?.groupValues?.get(1)?.toLongOrNull()
