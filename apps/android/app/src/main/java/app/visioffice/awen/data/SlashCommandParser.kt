package app.visioffice.awen.data

sealed class SlashCommand {
    data class SetStatus(val emoji: String, val text: String) : SlashCommand()
    data object ClearStatus : SlashCommand()
    data class SetDnd(val minutes: Int) : SlashCommand()
    data class Remind(val durationSeconds: Long, val text: String) : SlashCommand()
    data class OpenDm(val handles: List<String>) : SlashCommand()
    data class Shrug(val text: String) : SlashCommand()
    data class Me(val text: String) : SlashCommand()
    data class Topic(val text: String) : SlashCommand()
    data class Jam(val title: String) : SlashCommand()
}

object SlashCommandParser {
    private val durationRegex = Regex("^(\\d+)([smhdSMHD])$")
    private val shortcodeEmojiRegex = Regex("^:[a-zA-Z0-9_+-]+:$")

    fun parse(raw: String): SlashCommand? {
        val trimmed = raw.trim()
        if (!trimmed.startsWith("/")) return null
        val body = trimmed.removePrefix("/").trim()
        if (body.isEmpty()) return null

        val parts = body.split(Regex("\\s+"), limit = 2)
        val cmd = parts[0].lowercase()
        val arg = parts.getOrNull(1)?.trim().orEmpty()

        return when (cmd) {
            "status" -> parseStatus(arg)
            "dnd" -> parseDnd(arg)
            "remind" -> parseRemind(arg)
            "dm" -> parseDm(arg)
            "shrug" -> SlashCommand.Shrug(arg)
            "me" -> if (arg.isNotEmpty()) SlashCommand.Me(arg) else null
            "topic" -> if (arg.isNotEmpty()) SlashCommand.Topic(arg) else null
            "sync", "jam" -> SlashCommand.Jam(arg)
            else -> null
        }
    }

    fun parseDurationSeconds(token: String): Long? {
        val match = durationRegex.matchEntire(token.trim()) ?: return null
        val amount = match.groupValues[1].toLongOrNull() ?: return null
        if (amount <= 0L) return null
        val unit = match.groupValues[2].lowercase()
        return when (unit) {
            "s" -> amount
            "m" -> amount * 60L
            "h" -> amount * 3_600L
            "d" -> amount * 86_400L
            else -> null
        }
    }

    private fun parseStatus(arg: String): SlashCommand {
        if (arg.isEmpty() || arg.equals("clear", ignoreCase = true)) {
            return SlashCommand.ClearStatus
        }
        val tokens = arg.split(Regex("\\s+"), limit = 2)
        val first = tokens[0]
        val rest = tokens.getOrNull(1)?.trim().orEmpty()
        return if (looksLikeEmoji(first)) {
            SlashCommand.SetStatus(emoji = first, text = rest)
        } else {
            SlashCommand.SetStatus(emoji = "", text = arg)
        }
    }

    private fun looksLikeEmoji(token: String): Boolean {
        if (token.isEmpty()) return false
        if (shortcodeEmojiRegex.matches(token)) return true
        if (token.length > 12) return false
        val firstCodePoint = token.codePointAt(0)
        // ASCII letters, digits, or punctuation are plain text, not emoji
        if (firstCodePoint < 0x80) return false
        return !Character.isLetterOrDigit(firstCodePoint)
    }

    private fun parseDnd(arg: String): SlashCommand? {
        if (arg.isEmpty()) return null
        val lower = arg.lowercase()
        if (lower == "off" || lower == "clear" || lower == "0") {
            return SlashCommand.SetDnd(minutes = 0)
        }
        val plainMinutes = lower.toIntOrNull()
        if (plainMinutes != null) {
            return if (plainMinutes >= 0) SlashCommand.SetDnd(minutes = plainMinutes) else null
        }
        val seconds = parseDurationSeconds(lower) ?: return null
        val minutes = ((seconds + 59L) / 60L).toInt().coerceAtLeast(1)
        return SlashCommand.SetDnd(minutes = minutes)
    }

    private fun parseRemind(arg: String): SlashCommand? {
        if (arg.isEmpty()) return null
        var rest = arg
        if (rest.startsWith("in ", ignoreCase = true)) {
            rest = rest.substring(3).trim()
        }
        val tokens = rest.split(Regex("\\s+"), limit = 2)
        if (tokens.size < 2) return null
        val durationSeconds = parseDurationSeconds(tokens[0]) ?: return null
        val text = tokens[1].trim()
        if (text.isEmpty()) return null
        return SlashCommand.Remind(durationSeconds = durationSeconds, text = text)
    }

    private fun parseDm(arg: String): SlashCommand? {
        if (arg.isEmpty()) return null
        val handles = arg
            .split(Regex("[\\s,]+"))
            .map { it.trim().removePrefix("@").lowercase() }
            .filter { it.isNotEmpty() }
            .distinct()
        if (handles.isEmpty()) return null
        return SlashCommand.OpenDm(handles = handles)
    }
}
