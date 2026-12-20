import AwenKit
import SwiftUI

// MARK: - Reaction Pills Bar (Standard + Workspace Custom Emoji + "+" Trigger)

struct MessageReactionsBarView: View {
    @Environment(AppStore.self) private var store

    let message: Message
    let onAddReaction: () -> Void

    private var customEmojiMap: [String: CustomEmoji] {
        Dictionary(
            store.customEmoji.map { ($0.shortcode.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    var body: some View {
        let rxList = store.reactionsByMessage[message.id] ?? []
        if !rxList.isEmpty {
            let grouped = Dictionary(grouping: rxList, by: \.emoji)
            let map = customEmojiMap

            WrappingHStack(spacing: 6, lineSpacing: 6) {
                ForEach(grouped.keys.sorted(), id: \.self) { emoji in
                    let count = grouped[emoji]?.count ?? 0
                    let mine = grouped[emoji]?.contains(where: { $0.actorId == store.me?.id }) ?? false
                    Button {
                        Task { await store.toggleReaction(messageId: message.id, emoji: emoji) }
                    } label: {
                        HStack(spacing: 4) {
                            EmojiGlyphView(emoji: emoji, customMap: map, size: 15)
                            Text("\(count)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(mine ? AwenTheme.accentHover : AwenTheme.textPrimary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(mine ? AwenTheme.accentSoft : AwenTheme.bgSurface, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(
                                mine ? AwenTheme.accent.opacity(0.6) : AwenTheme.border,
                                lineWidth: 1
                            )
                        )
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onAddReaction) {
                    Image(systemName: "face.smiling.inverse")
                        .font(.caption)
                        .foregroundStyle(AwenTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(AwenTheme.bgSurface, in: Capsule())
                        .overlay(Capsule().strokeBorder(AwenTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add reaction")
            }
            .padding(.top, 2)
        }
    }
}

/// Renders either a workspace `:custom:` image or a standard Unicode emoji glyph.
struct EmojiGlyphView: View {
    let emoji: String
    let customMap: [String: CustomEmoji]
    var size: CGFloat = 18

    var body: some View {
        if let ce = resolvedCustomEmoji {
            CustomEmojiImageView(emoji: ce, size: size)
        } else {
            Text(emoji)
                .font(.system(size: size))
        }
    }

    private var resolvedCustomEmoji: CustomEmoji? {
        guard emoji.hasPrefix(":"), emoji.hasSuffix(":"), emoji.count > 2 else { return nil }
        let code = String(emoji.dropFirst().dropLast()).lowercased()
        return customMap[code]
    }
}

// MARK: - Searchable Emoji Picker Sheet

struct EmojiPickerSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let onSelect: (String) -> Void

    @State private var searchText = ""
    @State private var selectedCategory: Category = .all
    @State private var recentEmojis: [String] = RecentEmojiStore.load()

    enum Category: String, CaseIterable, Identifiable {
        case all = "All"
        case custom = "Custom"
        case smileys = "Smileys"
        case gestures = "Gestures"
        case hearts = "Hearts"
        case objects = "Objects"
        case nature = "Nature"
        case food = "Food"
        case symbols = "Symbols"
        var id: String { rawValue }
    }

    private var customMap: [String: CustomEmoji] {
        Dictionary(
            store.customEmoji.map { ($0.shortcode.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private var normalizedQuery: String {
        searchText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    }

    private var availableCategories: [Category] {
        if store.customEmoji.isEmpty {
            return Category.allCases.filter { $0 != .custom }
        }
        return Category.allCases
    }

    private var filteredCustom: [CustomEmoji] {
        guard selectedCategory == .all || selectedCategory == .custom else { return [] }
        let q = normalizedQuery
        if q.isEmpty { return store.customEmoji }
        return store.customEmoji.filter { $0.shortcode.lowercased().contains(q) }
    }

    private var filteredStandard: [EmojiEntry] {
        guard selectedCategory != .custom else { return [] }
        let q = normalizedQuery
        return EmojiCatalog.all.filter { entry in
            if selectedCategory != .all && entry.category != selectedCategory {
                return false
            }
            if q.isEmpty { return true }
            return entry.keywords.contains(q) || entry.glyph == q
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 42, maximum: 48), spacing: 6)]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Search field
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AwenTheme.textMuted)
                    TextField("Search emoji…", text: $searchText)
                        .textFieldStyle(.plain)
                        .foregroundStyle(AwenTheme.textPrimary)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(AwenTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(AwenTheme.bgComposer, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(AwenTheme.border, lineWidth: 1)
                )
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)

                // Category chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(availableCategories) { cat in
                            let isSelected = selectedCategory == cat
                            Button {
                                selectedCategory = cat
                            } label: {
                                Text(cat.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isSelected ? AwenTheme.textPrimary : AwenTheme.textSecondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(isSelected ? AwenTheme.bgActive : AwenTheme.bgSurface, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            isSelected ? AwenTheme.accent.opacity(0.6) : AwenTheme.border,
                                            lineWidth: 1
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }

                Divider().overlay(AwenTheme.border)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if normalizedQuery.isEmpty && selectedCategory == .all && !recentEmojis.isEmpty {
                            sectionTitle("Recently Used")
                            LazyVGrid(columns: columns, spacing: 8) {
                                ForEach(recentEmojis, id: \.self) { emoji in
                                    Button {
                                        pick(emoji)
                                    } label: {
                                        EmojiGlyphView(emoji: emoji, customMap: customMap, size: 24)
                                            .frame(width: 42, height: 42)
                                            .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !filteredCustom.isEmpty {
                            sectionTitle("Workspace Custom")
                            LazyVGrid(columns: columns, spacing: 8) {
                                ForEach(filteredCustom) { ce in
                                    Button {
                                        pick(":\(ce.shortcode):")
                                    } label: {
                                        CustomEmojiImageView(emoji: ce, size: 26)
                                            .frame(width: 42, height: 42)
                                            .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .help(":\(ce.shortcode):")
                                }
                            }
                        }

                        if !filteredStandard.isEmpty {
                            if !filteredCustom.isEmpty || (!recentEmojis.isEmpty && selectedCategory == .all && normalizedQuery.isEmpty) {
                                sectionTitle(selectedCategory == .all ? "Emoji" : selectedCategory.rawValue)
                            }
                            LazyVGrid(columns: columns, spacing: 8) {
                                ForEach(filteredStandard) { entry in
                                    Button {
                                        pick(entry.glyph)
                                    } label: {
                                        Text(entry.glyph)
                                            .font(.system(size: 26))
                                            .frame(width: 42, height: 42)
                                            .background(AwenTheme.bgSurface.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if filteredCustom.isEmpty && filteredStandard.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                                .padding(.top, 24)
                        }
                    }
                    .padding(14)
                }
            }
            .background(AwenTheme.bgMain.ignoresSafeArea())
            .navigationTitle("Add Reaction")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(AwenTheme.bgMain, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.bold))
            .foregroundStyle(AwenTheme.textMuted)
            .tracking(0.6)
    }

    private func pick(_ emoji: String) {
        RecentEmojiStore.record(emoji)
        recentEmojis = RecentEmojiStore.load()
        onSelect(emoji)
        dismiss()
    }
}

// MARK: - Recently Used Persistence

private enum RecentEmojiStore {
    private static let key = "awen.ios.recentEmojis"
    private static let maxCount = 16

    static func load() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func record(_ emoji: String) {
        var current = load().filter { $0 != emoji }
        current.insert(emoji, at: 0)
        if current.count > maxCount {
            current = Array(current.prefix(maxCount))
        }
        UserDefaults.standard.set(current, forKey: key)
    }
}

// MARK: - Curated Emoji Catalog

struct EmojiEntry: Identifiable {
    let glyph: String
    let keywords: String
    let category: EmojiPickerSheetView.Category
    var id: String { glyph }
}

private enum EmojiCatalog {
    static let all: [EmojiEntry] = [
        // Smileys
        EmojiEntry(glyph: "😀", keywords: "grin smile happy", category: .smileys),
        EmojiEntry(glyph: "😃", keywords: "smiley happy joy", category: .smileys),
        EmojiEntry(glyph: "😄", keywords: "smile laugh happy", category: .smileys),
        EmojiEntry(glyph: "😁", keywords: "grinning teeth smile", category: .smileys),
        EmojiEntry(glyph: "😅", keywords: "sweat smile relief nervous", category: .smileys),
        EmojiEntry(glyph: "😂", keywords: "joy laugh lol tears", category: .smileys),
        EmojiEntry(glyph: "🤣", keywords: "rofl laugh lol", category: .smileys),
        EmojiEntry(glyph: "😊", keywords: "blush smile warm", category: .smileys),
        EmojiEntry(glyph: "😉", keywords: "wink flirt", category: .smileys),
        EmojiEntry(glyph: "😍", keywords: "heart eyes love", category: .smileys),
        EmojiEntry(glyph: "🤩", keywords: "star struck excited wow", category: .smileys),
        EmojiEntry(glyph: "😎", keywords: "sunglasses cool", category: .smileys),
        EmojiEntry(glyph: "🥳", keywords: "party celebrate birthday", category: .smileys),
        EmojiEntry(glyph: "🤔", keywords: "thinking hmm wonder", category: .smileys),
        EmojiEntry(glyph: "🫡", keywords: "salute yes sir acknowledge", category: .smileys),
        EmojiEntry(glyph: "🤝", keywords: "handshake deal agree", category: .smileys),
        EmojiEntry(glyph: "😮", keywords: "open mouth surprised wow", category: .smileys),
        EmojiEntry(glyph: "🤯", keywords: "mind blown shocked", category: .smileys),
        EmojiEntry(glyph: "😳", keywords: "flushed embarrassed", category: .smileys),
        EmojiEntry(glyph: "🥺", keywords: "pleading puppy eyes", category: .smileys),
        EmojiEntry(glyph: "😢", keywords: "cry sad tear", category: .smileys),
        EmojiEntry(glyph: "😭", keywords: "sob crying loud", category: .smileys),
        EmojiEntry(glyph: "😤", keywords: "triumph huff frustrated", category: .smileys),
        EmojiEntry(glyph: "😠", keywords: "angry mad", category: .smileys),
        EmojiEntry(glyph: "🫠", keywords: "melting awkward", category: .smileys),
        EmojiEntry(glyph: "😬", keywords: "grimace awkward yikes", category: .smileys),
        EmojiEntry(glyph: "🙄", keywords: "eye roll whatever", category: .smileys),
        EmojiEntry(glyph: "😴", keywords: "sleeping tired zzz", category: .smileys),
        EmojiEntry(glyph: "🤓", keywords: "nerd glasses geek", category: .smileys),
        EmojiEntry(glyph: "🤖", keywords: "robot bot ai agent", category: .smileys),
        EmojiEntry(glyph: "👻", keywords: "ghost boo spooky", category: .smileys),
        EmojiEntry(glyph: "💀", keywords: "skull dead rip", category: .smileys),

        // Gestures
        EmojiEntry(glyph: "👍", keywords: "thumbs up yes ok +1 approve", category: .gestures),
        EmojiEntry(glyph: "👎", keywords: "thumbs down no -1", category: .gestures),
        EmojiEntry(glyph: "👏", keywords: "clap applause bravo", category: .gestures),
        EmojiEntry(glyph: "🙌", keywords: "raised hands hooray celebrate", category: .gestures),
        EmojiEntry(glyph: "🙏", keywords: "pray thanks please gratitude", category: .gestures),
        EmojiEntry(glyph: "👌", keywords: "ok hand perfect", category: .gestures),
        EmojiEntry(glyph: "✌️", keywords: "peace victory", category: .gestures),
        EmojiEntry(glyph: "🤞", keywords: "crossed fingers luck hope", category: .gestures),
        EmojiEntry(glyph: "👋", keywords: "wave hello hi bye", category: .gestures),
        EmojiEntry(glyph: "💪", keywords: "muscle strong flex", category: .gestures),
        EmojiEntry(glyph: "👀", keywords: "eyes look watching review", category: .gestures),
        EmojiEntry(glyph: "🧠", keywords: "brain smart idea think", category: .gestures),
        EmojiEntry(glyph: "🫶", keywords: "heart hands love", category: .gestures),
        EmojiEntry(glyph: "☝️", keywords: "point up this", category: .gestures),
        EmojiEntry(glyph: "👇", keywords: "point down below", category: .gestures),
        EmojiEntry(glyph: "👉", keywords: "point right", category: .gestures),

        // Hearts
        EmojiEntry(glyph: "❤️", keywords: "red heart love", category: .hearts),
        EmojiEntry(glyph: "🧡", keywords: "orange heart awen", category: .hearts),
        EmojiEntry(glyph: "💛", keywords: "yellow heart", category: .hearts),
        EmojiEntry(glyph: "💚", keywords: "green heart", category: .hearts),
        EmojiEntry(glyph: "💙", keywords: "blue heart", category: .hearts),
        EmojiEntry(glyph: "💜", keywords: "purple heart indigo", category: .hearts),
        EmojiEntry(glyph: "🤍", keywords: "white heart", category: .hearts),
        EmojiEntry(glyph: "💔", keywords: "broken heart", category: .hearts),
        EmojiEntry(glyph: "💯", keywords: "100 hundred perfect agree", category: .hearts),
        EmojiEntry(glyph: "✨", keywords: "sparkles magic shine", category: .hearts),
        EmojiEntry(glyph: "🔥", keywords: "fire lit hot awesome", category: .hearts),
        EmojiEntry(glyph: "🎉", keywords: "tada party confetti celebrate", category: .hearts),
        EmojiEntry(glyph: "🎊", keywords: "confetti ball celebrate", category: .hearts),
        EmojiEntry(glyph: "🏆", keywords: "trophy win award", category: .hearts),
        EmojiEntry(glyph: "🥇", keywords: "gold medal first", category: .hearts),
        EmojiEntry(glyph: "🌟", keywords: "star glow", category: .hearts),

        // Objects & Work
        EmojiEntry(glyph: "🚀", keywords: "rocket ship launch deploy fast", category: .objects),
        EmojiEntry(glyph: "💡", keywords: "bulb idea tip", category: .objects),
        EmojiEntry(glyph: "🐛", keywords: "bug issue insect", category: .objects),
        EmojiEntry(glyph: "🔧", keywords: "wrench fix tool", category: .objects),
        EmojiEntry(glyph: "🔨", keywords: "hammer build", category: .objects),
        EmojiEntry(glyph: "⚙️", keywords: "gear settings config", category: .objects),
        EmojiEntry(glyph: "📦", keywords: "package release box ship", category: .objects),
        EmojiEntry(glyph: "📝", keywords: "memo note write doc", category: .objects),
        EmojiEntry(glyph: "📌", keywords: "pin pushpin", category: .objects),
        EmojiEntry(glyph: "📎", keywords: "paperclip attach", category: .objects),
        EmojiEntry(glyph: "🔒", keywords: "lock security private", category: .objects),
        EmojiEntry(glyph: "🔑", keywords: "key auth secret", category: .objects),
        EmojiEntry(glyph: "💻", keywords: "laptop computer code dev", category: .objects),
        EmojiEntry(glyph: "📱", keywords: "phone mobile ios", category: .objects),
        EmojiEntry(glyph: "📣", keywords: "megaphone announce", category: .objects),
        EmojiEntry(glyph: "🔔", keywords: "bell notification alert", category: .objects),
        EmojiEntry(glyph: "⏰", keywords: "alarm clock reminder time", category: .objects),
        EmojiEntry(glyph: "📅", keywords: "calendar schedule date", category: .objects),
        EmojiEntry(glyph: "📊", keywords: "chart analytics metrics", category: .objects),
        EmojiEntry(glyph: "📈", keywords: "chart up growth stonks", category: .objects),
        EmojiEntry(glyph: "💰", keywords: "money bag revenue", category: .objects),
        EmojiEntry(glyph: "🎯", keywords: "target bullseye goal", category: .objects),

        // Nature
        EmojiEntry(glyph: "☀️", keywords: "sun sunny morning", category: .nature),
        EmojiEntry(glyph: "🌙", keywords: "moon night sleep", category: .nature),
        EmojiEntry(glyph: "⚡", keywords: "zap lightning fast electric", category: .nature),
        EmojiEntry(glyph: "🌈", keywords: "rainbow", category: .nature),
        EmojiEntry(glyph: "🌊", keywords: "wave ocean water", category: .nature),
        EmojiEntry(glyph: "🌱", keywords: "seedling grow fresh", category: .nature),
        EmojiEntry(glyph: "🍀", keywords: "clover luck", category: .nature),
        EmojiEntry(glyph: "🐶", keywords: "dog puppy", category: .nature),
        EmojiEntry(glyph: "🐱", keywords: "cat kitty", category: .nature),
        EmojiEntry(glyph: "🦄", keywords: "unicorn magic", category: .nature),
        EmojiEntry(glyph: "🐝", keywords: "bee busy", category: .nature),
        EmojiEntry(glyph: "🦉", keywords: "owl night wise", category: .nature),

        // Food
        EmojiEntry(glyph: "☕", keywords: "coffee espresso morning", category: .food),
        EmojiEntry(glyph: "🍵", keywords: "tea matcha", category: .food),
        EmojiEntry(glyph: "🍕", keywords: "pizza slice lunch", category: .food),
        EmojiEntry(glyph: "🌮", keywords: "taco tuesday", category: .food),
        EmojiEntry(glyph: "🍔", keywords: "burger lunch", category: .food),
        EmojiEntry(glyph: "🍣", keywords: "sushi", category: .food),
        EmojiEntry(glyph: "🍩", keywords: "donut sweet", category: .food),
        EmojiEntry(glyph: "🎂", keywords: "cake birthday", category: .food),
        EmojiEntry(glyph: "🍺", keywords: "beer cheers drinks", category: .food),
        EmojiEntry(glyph: "🥂", keywords: "champagne toast cheers", category: .food),
        EmojiEntry(glyph: "🍿", keywords: "popcorn watch drama", category: .food),
        EmojiEntry(glyph: "🌶️", keywords: "pepper spicy hot", category: .food),

        // Symbols
        EmojiEntry(glyph: "✅", keywords: "check white_check_mark done yes complete", category: .symbols),
        EmojiEntry(glyph: "❌", keywords: "x cross no wrong cancel", category: .symbols),
        EmojiEntry(glyph: "⚠️", keywords: "warning caution alert", category: .symbols),
        EmojiEntry(glyph: "🚫", keywords: "no_entry blocked stop", category: .symbols),
        EmojiEntry(glyph: "❓", keywords: "question mark", category: .symbols),
        EmojiEntry(glyph: "❗", keywords: "exclamation important", category: .symbols),
        EmojiEntry(glyph: "➕", keywords: "plus add", category: .symbols),
        EmojiEntry(glyph: "➖", keywords: "minus remove", category: .symbols),
        EmojiEntry(glyph: "🔄", keywords: "arrows refresh sync retry", category: .symbols),
        EmojiEntry(glyph: "⬆️", keywords: "arrow up", category: .symbols),
        EmojiEntry(glyph: "⬇️", keywords: "arrow down", category: .symbols),
        EmojiEntry(glyph: "➡️", keywords: "arrow right next", category: .symbols),
        EmojiEntry(glyph: "🟢", keywords: "green circle online go", category: .symbols),
        EmojiEntry(glyph: "🟡", keywords: "yellow circle pending", category: .symbols),
        EmojiEntry(glyph: "🔴", keywords: "red circle error stop", category: .symbols),
        EmojiEntry(glyph: "🟣", keywords: "purple circle", category: .symbols),
    ]
}
