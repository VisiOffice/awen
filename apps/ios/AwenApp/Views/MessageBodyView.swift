import AwenKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Structured Markdown message body renderer supporting fenced code blocks (with Copy),
/// blockquotes, bullet & numbered lists, inline code styling, tappable `@mention` &
/// `#channel` pills, and workspace custom `:shortcode:` emoji.
struct MessageBodyView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var systemOpenURL

    let text: String

    private var customEmojiMap: [String: CustomEmoji] {
        Dictionary(
            store.customEmoji.map { ($0.shortcode.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    var body: some View {
        let blocks = MarkdownBlockParser.parse(text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .codeBlock(language, code):
                    CodeBlockCardView(language: language, code: code)
                case let .quote(lines):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(AwenTheme.accent)
                            .frame(width: 3)
                        inlineContentView(lines.joined(separator: "\n"), isQuote: true)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AwenTheme.bgSurface.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                case let .bullet(item):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.body.bold())
                            .foregroundStyle(AwenTheme.accent)
                        inlineContentView(item, isQuote: false)
                    }
                    .padding(.leading, 4)
                case let .numbered(prefix, item):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(prefix).")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(AwenTheme.accent)
                        inlineContentView(item, isQuote: false)
                    }
                    .padding(.leading, 4)
                case let .paragraph(paragraph):
                    inlineContentView(paragraph, isQuote: false)
                }
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            handleCustomURL(url)
        })
    }

    @ViewBuilder
    private func inlineContentView(_ raw: String, isQuote: Bool) -> some View {
        let customMap = customEmojiMap
        // If the entire block consists solely of 1–6 custom emoji shortcodes, show jumbo stickers!
        if !customMap.isEmpty, let jumbo = standaloneCustomEmojis(in: raw, map: customMap) {
            HStack(spacing: 6) {
                ForEach(Array(jumbo.enumerated()), id: \.offset) { _, emoji in
                    CustomEmojiImageView(emoji: emoji, size: 36)
                }
            }
        } else if !customMap.isEmpty, let segments = splitCustomEmojiSegments(in: raw, map: customMap) {
            // Mix of text and custom emoji images
            InlineCustomEmojiRowView(
                segments: segments,
                isQuote: isQuote,
                buildAttributed: { str in
                    buildAttributedString(str, isQuote: isQuote)
                }
            )
        } else {
            Text(buildAttributedString(raw, isQuote: isQuote))
                .font(.body)
                .foregroundStyle(isQuote ? AwenTheme.textSecondary : AwenTheme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func buildAttributedString(_ raw: String, isQuote: Bool) -> AttributedString {
        var attr: AttributedString
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                allowsExtendedAttributes: false,
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        ) {
            attr = parsed
        } else {
            attr = AttributedString(raw)
        }

        // Style inline code spans & links cleanly on the midnight-indigo palette
        for run in attr.runs {
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                attr[run.range].font = .system(.callout, design: .monospaced)
                attr[run.range].foregroundColor = AwenTheme.accentHover
                attr[run.range].backgroundColor = AwenTheme.bgCard
            } else if run.link != nil {
                attr[run.range].foregroundColor = AwenTheme.accentHover
                attr[run.range].underlineStyle = .single
            }
        }

        // Highlight @mentions and #channels (skipping runs that are inline code or already linked)
        let actorsByHandle = Dictionary(
            store.actors.map { ($0.handle.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let channelsByName = Dictionary(
            store.channels.filter { !$0.isDM }.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let plain = String(attr.characters)
        highlightMentions(in: &attr, plain: plain, actorsByHandle: actorsByHandle)
        highlightChannels(in: &attr, plain: plain, channelsByName: channelsByName)

        if isQuote {
            attr.foregroundColor = AwenTheme.textSecondary
        }
        return attr
    }

    private func highlightMentions(
        in attr: inout AttributedString,
        plain: String,
        actorsByHandle: [String: Actor]
    ) {
        guard let regex = Self.mentionRegex else { return }
        let nsRange = NSRange(plain.startIndex ..< plain.endIndex, in: plain)
        let broadcastHandles: Set<String> = ["here", "channel", "everyone", "all"]

        for match in regex.matches(in: plain, options: [], range: nsRange) {
            guard match.numberOfRanges >= 2,
                  let tokenRange = Range(match.range(at: 1), in: plain) else { continue }
            let token = String(plain[tokenRange])
            let handle = String(token.dropFirst()).lowercased()
            let actor = actorsByHandle[handle]
            let isBroadcast = broadcastHandles.contains(handle)
            guard actor != nil || isBroadcast else { continue }

            guard let attrRange = Range(tokenRange, in: attr) else { continue }
            if isCodeOrLink(attr, range: attrRange) { continue }

            attr[attrRange].foregroundColor = isBroadcast ? AwenTheme.amber : AwenTheme.accentHover
            attr[attrRange].backgroundColor = isBroadcast ? AwenTheme.amber.opacity(0.16) : AwenTheme.accentSoft
            attr[attrRange].font = .body.weight(.semibold)
            if let actor, let encoded = actor.id.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
               let url = URL(string: "awen-mention://\(encoded)") {
                attr[attrRange].link = url
            }
        }
    }

    private func highlightChannels(
        in attr: inout AttributedString,
        plain: String,
        channelsByName: [String: Channel]
    ) {
        guard let regex = Self.channelRegex else { return }
        let nsRange = NSRange(plain.startIndex ..< plain.endIndex, in: plain)

        for match in regex.matches(in: plain, options: [], range: nsRange) {
            guard match.numberOfRanges >= 2,
                  let tokenRange = Range(match.range(at: 1), in: plain) else { continue }
            let token = String(plain[tokenRange])
            let name = String(token.dropFirst()).lowercased()
            guard let channel = channelsByName[name] else { continue }

            guard let attrRange = Range(tokenRange, in: attr) else { continue }
            if isCodeOrLink(attr, range: attrRange) { continue }

            attr[attrRange].foregroundColor = AwenTheme.accentHover
            attr[attrRange].backgroundColor = AwenTheme.accentSoft
            attr[attrRange].font = .body.weight(.medium)
            if let encoded = channel.id.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
               let url = URL(string: "awen-channel://\(encoded)") {
                attr[attrRange].link = url
            }
        }
    }

    private func isCodeOrLink(_ attr: AttributedString, range: Range<AttributedString.Index>) -> Bool {
        for run in attr[range].runs {
            if run.link != nil { return true }
            if let intent = run.inlinePresentationIntent, intent.contains(.code) { return true }
        }
        return false
    }

    private func handleCustomURL(_ url: URL) -> OpenURLAction.Result {
        switch url.scheme {
        case "awen-mention":
            if let actorId = url.host?.removingPercentEncoding {
                store.inspectActor(actorId: actorId)
            }
            return .handled
        case "awen-channel":
            if let channelId = url.host?.removingPercentEncoding {
                Task { await store.selectChannel(channelId) }
            }
            return .handled
        default:
            systemOpenURL(url)
            return .handled
        }
    }

    // MARK: Custom Emoji Shortcode Helpers

    private func standaloneCustomEmojis(in raw: String, map: [String: CustomEmoji]) -> [CustomEmoji]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tokens = trimmed.split { $0.isWhitespace }
        guard !tokens.isEmpty, tokens.count <= 6 else { return nil }
        var matched: [CustomEmoji] = []
        for token in tokens {
            let s = String(token)
            guard s.hasPrefix(":"), s.hasSuffix(":"), s.count > 2 else { return nil }
            let code = String(s.dropFirst().dropLast()).lowercased()
            guard let ce = map[code] else { return nil }
            matched.append(ce)
        }
        return matched
    }

    enum InlineSegment: Identifiable {
        case text(id: Int, content: String)
        case customEmoji(id: Int, emoji: CustomEmoji)

        var id: Int {
            switch self {
            case let .text(id, _): return id
            case let .customEmoji(id, _): return id
            }
        }
    }

    private func splitCustomEmojiSegments(in raw: String, map: [String: CustomEmoji]) -> [InlineSegment]? {
        guard let regex = Self.shortcodeRegex else { return nil }
        let nsRange = NSRange(raw.startIndex ..< raw.endIndex, in: raw)
        let matches = regex.matches(in: raw, options: [], range: nsRange)
        guard !matches.isEmpty else { return nil }

        var segments: [InlineSegment] = []
        var cursor = raw.startIndex
        var foundAny = false
        var nextId = 0

        for match in matches {
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range(at: 0), in: raw),
                  let codeRange = Range(match.range(at: 1), in: raw) else { continue }
            let code = String(raw[codeRange]).lowercased()
            guard let ce = map[code] else { continue }

            foundAny = true
            if cursor < fullRange.lowerBound {
                let slice = String(raw[cursor ..< fullRange.lowerBound])
                segments.append(.text(id: nextId, content: slice))
                nextId += 1
            }
            segments.append(.customEmoji(id: nextId, emoji: ce))
            nextId += 1
            cursor = fullRange.upperBound
        }

        guard foundAny else { return nil }
        if cursor < raw.endIndex {
            segments.append(.text(id: nextId, content: String(raw[cursor ..< raw.endIndex])))
        }
        return segments
    }

    private static let mentionRegex = try? NSRegularExpression(pattern: #"(?:^|(?<=\s|\())(@[A-Za-z0-9._-]+)"#)
    private static let channelRegex = try? NSRegularExpression(pattern: #"(?:^|(?<=\s|\())(#[a-z0-9][a-z0-9_-]*)"#)
    private static let shortcodeRegex = try? NSRegularExpression(pattern: #":([A-Za-z0-9_+-]{2,40}):"#)
}

// MARK: - Inline Custom Emoji Row

private struct InlineCustomEmojiRowView: View {
    let segments: [MessageBodyView.InlineSegment]
    let isQuote: Bool
    let buildAttributed: (String) -> AttributedString

    var body: some View {
        WrappingHStack(spacing: 3, lineSpacing: 4) {
            ForEach(segments) { seg in
                switch seg {
                case let .text(_, content):
                    let trimmed = content
                    if !trimmed.isEmpty {
                        Text(buildAttributed(trimmed))
                            .font(.body)
                            .foregroundStyle(isQuote ? AwenTheme.textSecondary : AwenTheme.textPrimary)
                    }
                case let .customEmoji(_, emoji):
                    CustomEmojiImageView(emoji: emoji, size: 20)
                }
            }
        }
    }
}

/// Simple wrapping horizontal layout for inline mixed text/custom-emoji & reaction pills.
struct WrappingHStack: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0 && x + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, x - spacing)
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, max(0, x - spacing))
        return CGSize(width: proposal.width ?? maxRowWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: min(size.width, maxWidth), height: size.height)
            )
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Fenced Code Block Card

private struct CodeBlockCardView: View {
    let language: String?
    let code: String

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text((language?.isEmpty == false ? language! : "code").lowercased())
                    .font(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(AwenTheme.textMuted)
                Spacer()
                Button {
                    copyCode()
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(copied ? AwenTheme.onlineGreen : AwenTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(AwenTheme.bgCard)

            Rectangle()
                .fill(AwenTheme.border)
                .frame(height: 0.5)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(AwenTheme.textPrimary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(AwenTheme.bgComposer)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AwenTheme.border, lineWidth: 1)
        )
    }

    private func copyCode() {
        #if os(iOS)
        UIPasteboard.general.string = code
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        #endif
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copied = false
        }
    }
}

// MARK: - Custom Emoji Image View

struct CustomEmojiImageView: View {
    let emoji: CustomEmoji
    var size: CGFloat = 18

    var body: some View {
        Group {
            if let url = URL(string: emoji.imageUrl) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(AwenTheme.bgCard)
                }
            } else {
                Text(":\(emoji.shortcode):")
                    .font(.caption2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(":\(emoji.shortcode):")
    }
}

// MARK: - Block Markdown Parser

enum MarkdownBlock: Equatable {
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case quote([String])
    case bullet(String)
    case numbered(prefix: String, text: String)
}

enum MarkdownBlockParser {
    static func parse(_ input: String) -> [MarkdownBlock] {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var quoteLines: [String] = []

        func flushParagraph() {
            if !paragraphLines.isEmpty {
                let text = paragraphLines.joined(separator: "\n")
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(.paragraph(text))
                }
                paragraphLines.removeAll(keepingCapacity: true)
            }
        }

        func flushQuote() {
            if !quoteLines.isEmpty {
                blocks.append(.quote(quoteLines))
                quoteLines.removeAll(keepingCapacity: true)
            }
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block ```lang ... ```
            if trimmed.hasPrefix("```") {
                flushParagraph()
                flushQuote()
                let afterTicks = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                // Single-line fenced block e.g. ```foo```
                if afterTicks.hasSuffix("```") && afterTicks.count >= 3 {
                    let inner = String(afterTicks.dropLast(3))
                    blocks.append(.codeBlock(language: nil, code: inner))
                    i += 1
                    continue
                }
                let language = afterTicks.isEmpty ? nil : afterTicks
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Blank line separates paragraphs/quotes
            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                i += 1
                continue
            }

            // Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var q = String(trimmed.dropFirst())
                if q.hasPrefix(" ") { q = String(q.dropFirst()) }
                quoteLines.append(q)
                i += 1
                continue
            } else {
                flushQuote()
            }

            // Bullet list (- item / * item)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                blocks.append(.bullet(String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            // Numbered list (1. item)
            if let (prefix, rest) = parseNumberedList(trimmed) {
                flushParagraph()
                blocks.append(.numbered(prefix: prefix, text: rest))
                i += 1
                continue
            }

            paragraphLines.append(line)
            i += 1
        }

        flushParagraph()
        flushQuote()

        if blocks.isEmpty && !input.isEmpty {
            return [.paragraph(input)]
        }
        return blocks
    }

    private static func parseNumberedList(_ trimmed: String) -> (String, String)? {
        guard let dotIdx = trimmed.firstIndex(of: ".") else { return nil }
        let prefix = trimmed[..<dotIdx]
        guard !prefix.isEmpty, prefix.count <= 3, prefix.allSatisfy(\.isNumber) else { return nil }
        let afterDot = trimmed.index(after: dotIdx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        let restStart = trimmed.index(after: afterDot)
        return (String(prefix), String(trimmed[restStart...]))
    }
}
