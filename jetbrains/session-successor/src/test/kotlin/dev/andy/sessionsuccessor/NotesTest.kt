package dev.andy.sessionsuccessor

import java.nio.file.Files
import java.nio.file.Path
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class NotesTest {
    @Test
    fun `parses a launch note`() {
        assertEquals(
            LaunchNote("app-2", "/home/u/app", "max"),
            parseLaunchNote("""{"name":"app-2","cwd":"/home/u/app","effort":"max"}"""),
        )
    }

    @Test
    fun `rejects unsafe names`() {
        for (name in listOf("", "a b", "a;b", "a'b", "x".repeat(65))) {
            assertNull(parseLaunchNote("""{"name":"$name","cwd":"/home/u/app","effort":"max"}"""), "name <$name>")
        }
    }

    @Test
    fun `rejects an unknown effort or a missing field`() {
        assertNull(parseLaunchNote("""{"name":"app-2","cwd":"/home/u/app","effort":"ultra"}"""))
        assertNull(parseLaunchNote("""{"name":"app-2","cwd":"/home/u/app"}"""))
        assertNull(parseLaunchNote("""{"name":"app-2","effort":"max"}"""))
    }

    @Test
    fun `launch command is fixed text around the name and effort`() {
        assertEquals(
            "claude --effort high -n app-2 \"\$(cat \"\$HOME/.claude/session-successor/prompts/app-2.start.md\")\"",
            launchCommand(LaunchNote("app-2", "/x", "high")),
        )
    }

    @Test
    fun `a launch note older than a minute is stale`() {
        val t = Instant.parse("2026-12-15T10:00:00Z")
        assertTrue(isStaleLaunch(t, t.plusSeconds(61)))
        assertFalse(isStaleLaunch(t, t.plusSeconds(59)))
    }

    private val base = Path.of("/p/app")
    private val now = Instant.parse("2026-12-15T10:00:00Z")
    private fun note(cwd: String, effort: String = "max") = """{"name":"app-2","cwd":"$cwd","effort":"$effort"}"""

    @Test
    fun `starts a launch note for this project in the note's own folder`() {
        val decision = decideLaunch(note("/p/app/.claude/worktrees/x"), now, now, base)
        val start = assertIs<LaunchDecision.Start>(decision)
        assertEquals(Path.of("/p/app/.claude/worktrees/x"), start.dir)
        assertEquals("app-2", start.name)
    }

    @Test
    fun `leaves a launch note for another project to that project's window`() {
        assertEquals(LaunchDecision.Leave, decideLaunch(note("/p/app-2"), now, now, base))
        assertEquals(LaunchDecision.Leave, decideLaunch(note("/p/other"), now, now, base))
    }

    @Test
    fun `discards a stale or bad launch note`() {
        assertEquals(LaunchDecision.Discard, decideLaunch(note("/p/app"), now.minusSeconds(61), now, base))
        assertEquals(LaunchDecision.Discard, decideLaunch(note("/p/app", effort = "ultra"), now, now, base))
    }

    @Test
    fun `claims a launch note once, by renaming it`() {
        val inbox = Files.createTempDirectory("inbox")
        val launch = Files.writeString(inbox.resolve("app-2.launch"), note("/p/app"))
        assertTrue(claimLaunch(launch))
        assertFalse(Files.exists(launch))
        assertTrue(Files.exists(inbox.resolve("app-2.claimed")))
        assertFalse(claimLaunch(launch))
    }
}
