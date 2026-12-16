package app.visioffice.awen

import app.visioffice.awen.data.SlashCommand
import app.visioffice.awen.data.SlashCommandParser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SlashCommandParserTest {

    @Test
    fun parseStatusCommands() {
        assertEquals(
            SlashCommand.SetStatus(emoji = "🎯", text = "Deep focus"),
            SlashCommandParser.parse("/status 🎯 Deep focus"),
        )
        assertEquals(
            SlashCommand.SetStatus(emoji = "", text = "In a meeting"),
            SlashCommandParser.parse("/status In a meeting"),
        )
        assertEquals(
            SlashCommand.SetStatus(emoji = ":coffee:", text = "Coffee break"),
            SlashCommandParser.parse("/status :coffee: Coffee break"),
        )
        assertEquals(
            SlashCommand.ClearStatus,
            SlashCommandParser.parse("/status clear"),
        )
        assertEquals(
            SlashCommand.ClearStatus,
            SlashCommandParser.parse("/status"),
        )
    }

    @Test
    fun parseDndCommands() {
        assertEquals(SlashCommand.SetDnd(30), SlashCommandParser.parse("/dnd 30"))
        assertEquals(SlashCommand.SetDnd(45), SlashCommandParser.parse("/dnd 45m"))
        assertEquals(SlashCommand.SetDnd(120), SlashCommandParser.parse("/dnd 2h"))
        assertEquals(SlashCommand.SetDnd(1440), SlashCommandParser.parse("/dnd 1d"))
        assertEquals(SlashCommand.SetDnd(0), SlashCommandParser.parse("/dnd off"))
        assertEquals(SlashCommand.SetDnd(0), SlashCommandParser.parse("/dnd clear"))
        assertNull(SlashCommandParser.parse("/dnd invalid"))
        assertNull(SlashCommandParser.parse("/dnd"))
    }

    @Test
    fun parseRemindCommands() {
        assertEquals(
            SlashCommand.Remind(durationSeconds = 900L, text = "check deploy"),
            SlashCommandParser.parse("/remind 15m check deploy"),
        )
        assertEquals(
            SlashCommand.Remind(durationSeconds = 7200L, text = "review PR #42"),
            SlashCommandParser.parse("/remind in 2h review PR #42"),
        )
        assertEquals(
            SlashCommand.Remind(durationSeconds = 86400L, text = "follow up with client"),
            SlashCommandParser.parse("/remind 1d follow up with client"),
        )
        assertNull(SlashCommandParser.parse("/remind 15m"))
        assertNull(SlashCommandParser.parse("/remind soon check deploy"))
    }

    @Test
    fun parseDmCommands() {
        assertEquals(
            SlashCommand.OpenDm(listOf("alex")),
            SlashCommandParser.parse("/dm @alex"),
        )
        assertEquals(
            SlashCommand.OpenDm(listOf("alex", "sam", "riley")),
            SlashCommandParser.parse("/dm @Alex @sam, riley @alex"),
        )
        assertNull(SlashCommandParser.parse("/dm"))
    }

    @Test
    fun parseExistingAndInvalidCommands() {
        assertEquals(SlashCommand.Shrug("idk"), SlashCommandParser.parse("/shrug idk"))
        assertEquals(SlashCommand.Me("waves"), SlashCommandParser.parse("/me waves"))
        assertEquals(SlashCommand.Topic("Sprint 4"), SlashCommandParser.parse("/topic Sprint 4"))
        assertEquals(SlashCommand.Jam("Standup"), SlashCommandParser.parse("/sync Standup"))
        assertEquals(SlashCommand.Jam("Standup"), SlashCommandParser.parse("/jam Standup"))
        assertNull(SlashCommandParser.parse("hello world"))
        assertNull(SlashCommandParser.parse("/unknown foo"))
    }
}
