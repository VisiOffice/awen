import Foundation

public enum SlashCommand: Equatable, Sendable {
    case status(emoji: String, text: String)
    case dnd(minutes: Int?) // nil means turn DND off
    case remind(remindAt: Int64, text: String)
    case remindList
    case dm(handles: [String])
    case shrug(text: String)
    case me(action: String)
    case topic(topic: String)
    case jam(title: String)
    case mute
    case unmute
    case invalid(usage: String)
}

public enum SlashCommandParser {
    private static let maxDndMinutes = 7 * 24 * 60

    public static func parse(_ raw: String, now: Date = Date()) -> SlashCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }

        let withoutSlash = trimmed.dropFirst()
        let parts = withoutSlash.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let cmdToken = parts.first else { return nil }
        let cmd = cmdToken.lowercased()
        let args = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""

        switch cmd {
        case "status":
            return parseStatus(args)
        case "dnd":
            return parseDnd(args)
        case "remind", "reminder":
            return parseRemind(args, now: now)
        case "dm", "msg":
            return parseDm(args)
        case "shrug":
            return .shrug(text: args)
        case "me":
            if args.isEmpty {
                return .invalid(usage: "Usage: /me <action>")
            }
            return .me(action: args)
        case "topic":
            if args.isEmpty {
                return .invalid(usage: "Usage: /topic <new topic> (or /topic clear)")
            }
            return .topic(topic: args.lowercased() == "clear" ? "" : args)
        case "sync", "jam":
            return .jam(title: args)
        case "mute":
            return .mute
        case "unmute":
            return .unmute
        default:
            return nil
        }
    }

    // MARK: - /status

    private static func parseStatus(_ args: String) -> SlashCommand {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "clear" {
            return .status(emoji: "", text: "")
        }

        if let firstChar = trimmed.first, isLikelyEmoji(firstChar) {
            let emoji = String(firstChar)
            let rest = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            return .status(
                emoji: String(emoji.prefix(80)),
                text: String(rest.prefix(80))
            )
        }

        return .status(emoji: "", text: String(trimmed.prefix(80)))
    }

    private static func isLikelyEmoji(_ char: Character) -> Bool {
        let scalars = char.unicodeScalars
        guard let first = scalars.first else { return false }
        if first.properties.isEmojiPresentation {
            return true
        }
        if first.properties.isEmoji && scalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x200D }) {
            return true
        }
        if first.value >= 0x238C && first.properties.isEmoji {
            return true
        }
        return false
    }

    // MARK: - /dnd

    private static func parseDnd(_ args: String) -> SlashCommand {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !token.isEmpty else {
            return .invalid(usage: "Usage: /dnd <minutes|30m|1h|2h|off>")
        }
        if token == "off" || token == "clear" || token == "0" || token == "resume" {
            return .dnd(minutes: nil)
        }
        if let minutes = parseDurationMinutes(token) {
            return .dnd(minutes: min(minutes, maxDndMinutes))
        }
        return .invalid(usage: "Usage: /dnd <minutes|30m|1h|2h|off>")
    }

    private static func parseDurationMinutes(_ raw: String) -> Int? {
        let compact = raw.replacingOccurrences(of: " ", with: "").lowercased()
        guard !compact.isEmpty else { return nil }
        var idx = compact.startIndex
        while idx < compact.endIndex && compact[idx].isNumber {
            idx = compact.index(after: idx)
        }
        guard idx > compact.startIndex, let amount = Int(compact[..<idx]), amount > 0 else {
            return nil
        }
        let unit = String(compact[idx...])
        switch unit {
        case "", "m", "min", "mins", "minute", "minutes":
            return amount
        case "h", "hr", "hrs", "hour", "hours":
            return amount * 60
        case "d", "day", "days":
            return amount * 24 * 60
        default:
            return nil
        }
    }

    // MARK: - /remind

    private static func parseRemind(_ args: String, now: Date) -> SlashCommand {
        var rest = args.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty || rest.lowercased() == "list" {
            return .remindList
        }

        // Allow optional leading "me " and/or "in "
        if let stripped = stripLeadingWord("me", from: rest) {
            rest = stripped
            if rest.isEmpty || rest.lowercased() == "list" {
                return .remindList
            }
        }
        if let stripped = stripLeadingWord("in", from: rest) {
            rest = stripped
        }

        guard let (seconds, remainder) = consumeDurationSeconds(from: rest), seconds > 0 else {
            return .invalid(usage: "Usage: /remind <15m|2h|1d> <text>")
        }

        var text = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        if let strippedTo = stripLeadingWord("to", from: text) {
            text = strippedTo
        }
        guard !text.isEmpty else {
            return .invalid(usage: "Please include reminder text, e.g. /remind 15m check deploy")
        }

        let remindAt = Int64(now.timeIntervalSince1970) + seconds
        return .remind(remindAt: remindAt, text: text)
    }

    private static func stripLeadingWord(_ word: String, from text: String) -> String? {
        let lower = text.lowercased()
        let prefix = word.lowercased()
        guard lower.hasPrefix(prefix) else { return nil }
        let afterIdx = text.index(text.startIndex, offsetBy: prefix.count)
        if afterIdx == text.endIndex {
            return ""
        }
        guard text[afterIdx].isWhitespace else { return nil }
        return String(text[afterIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parses one or more leading duration tokens such as "15m", "2h", "1d", "1h30m", "1h 30m".
    private static func consumeDurationSeconds(from input: String) -> (Int64, String)? {
        var remaining = input[...]
        var totalSeconds: Int64 = 0
        var matchedAny = false

        while true {
            remaining = remaining.drop(while: { $0.isWhitespace })
            guard let first = remaining.first, first.isNumber else { break }

            let digitsEnd = remaining.firstIndex(where: { !$0.isNumber }) ?? remaining.endIndex
            guard let qty = Int64(remaining[..<digitsEnd]), qty > 0 else { break }

            let afterDigits = remaining[digitsEnd...].drop(while: { $0.isWhitespace })
            let unitEnd = afterDigits.firstIndex(where: { !$0.isLetter }) ?? afterDigits.endIndex
            let unit = afterDigits[..<unitEnd].lowercased()

            let multiplier: Int64
            switch unit {
            case "w", "wk", "wks", "week", "weeks":
                multiplier = 7 * 86_400
            case "d", "day", "days":
                multiplier = 86_400
            case "h", "hr", "hrs", "hour", "hours":
                multiplier = 3_600
            case "m", "min", "mins", "minute", "minutes":
                multiplier = 60
            case "s", "sec", "secs", "second", "seconds":
                multiplier = 1
            default:
                return matchedAny ? (totalSeconds, String(remaining)) : nil
            }

            // Ensure the unit isn't immediately glued to another letter (already guaranteed)
            // and either ends the string, is followed by whitespace, or starts another digit (e.g. "1h30m").
            let afterUnit = afterDigits[unitEnd...]
            if let nextChar = afterUnit.first, !(nextChar.isWhitespace || nextChar.isNumber) {
                return matchedAny ? (totalSeconds, String(remaining)) : nil
            }

            totalSeconds += qty * multiplier
            matchedAny = true
            remaining = afterUnit

            let trimmedNext = remaining.drop(while: { $0.isWhitespace })
            if let afterAnd = stripLeadingWord("and", from: String(trimmedNext)) {
                // Only consume "and" if another number follows (e.g. "1h and 30m")
                if let c = afterAnd.first, c.isNumber {
                    remaining = afterAnd[...]
                }
            }
        }

        guard matchedAny else { return nil }
        return (totalSeconds, String(remaining))
    }

    // MARK: - /dm

    private static func parseDm(_ args: String) -> SlashCommand {
        let tokens = args
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map { token -> String in
                var s = String(token).trimmingCharacters(in: .whitespacesAndNewlines)
                while s.hasPrefix("@") {
                    s.removeFirst()
                }
                return s.lowercased()
            }
            .filter { !$0.isEmpty }

        var unique: [String] = []
        var seen: Set<String> = []
        for h in tokens where seen.insert(h).inserted {
            unique.append(h)
        }

        guard !unique.isEmpty else {
            return .invalid(usage: "Usage: /dm @handle [@handle2 ...]")
        }
        return .dm(handles: unique)
    }
}
