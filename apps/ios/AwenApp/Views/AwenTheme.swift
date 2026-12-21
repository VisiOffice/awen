import AwenKit
import SwiftUI

/// Midnight-indigo design tokens matching Web (`apps/web/src/styles.css`) and
/// Desktop (`apps/desktop/types.odin`) 1:1.
enum AwenTheme {
    static let bgMain = Color(hex: 0x0D0E14)
    static let bgSidebar = Color(hex: 0x10111A)
    static let bgComposer = Color(hex: 0x171923)
    static let bgSurface = Color(hex: 0x171925)
    static let bgCard = Color(hex: 0x1D202D)
    static let bgHover = Color(hex: 0x232738)
    static let bgActive = Color(hex: 0x292744)

    static let border = Color(hex: 0x222536)
    static let borderStrong = Color(hex: 0x323750)

    static let textPrimary = Color(hex: 0xEFF0F6)
    static let textSecondary = Color(hex: 0xA1A6BD)
    static let textMuted = Color(hex: 0x6E748D)

    static let accent = Color(hex: 0x8980FF)
    static let accentHover = Color(hex: 0x9B93FF)
    static let accentSoft = Color(hex: 0x8980FF).opacity(0.16)

    static let onlineGreen = Color(hex: 0x42D6A4)
    static let agentCyan = Color(hex: 0x38BDF8)
    static let brandOrange = Color(hex: 0xF96838)
    static let amber = Color(hex: 0xF59E0B)
    static let danger = Color(hex: 0xEF4444)

    /// App icon tile gradient (`assets/brand/awen-icon.svg`).
    static let iconTileTop = Color(hex: 0x1E273B)
    static let iconTileBottom = Color(hex: 0x111623)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

/// Timeline grouping and date-divider helpers matching Web (`App.tsx` & `MessageTimestamp.tsx`).
enum AwenTimelineHelpers {
    /// Same 5-minute continuation window as Web & Desktop.
    static let groupingWindowSeconds: Int64 = 300

    static func isSameLocalDay(_ a: Int64, _ b: Int64, calendar: Calendar = .current) -> Bool {
        guard a > 0, b > 0 else { return false }
        let dateA = Date(timeIntervalSince1970: TimeInterval(a))
        let dateB = Date(timeIntervalSince1970: TimeInterval(b))
        return calendar.isDate(dateA, inSameDayAs: dateB)
    }

    static func showDateDivider(for message: Message, after previous: Message?, calendar: Calendar = .current) -> Bool {
        guard message.createdAt > 0 else { return false }
        guard let previous else { return true }
        return !isSameLocalDay(previous.createdAt, message.createdAt, calendar: calendar)
    }

    static func isGroupedContinuation(
        _ message: Message,
        after previous: Message?,
        isPinned: Bool,
        calendar: Calendar = .current
    ) -> Bool {
        guard let previous else { return false }
        guard previous.authorId == message.authorId else { return false }
        guard isSameLocalDay(previous.createdAt, message.createdAt, calendar: calendar) else { return false }
        let delta = message.createdAt - previous.createdAt
        guard delta >= 0, delta <= groupingWindowSeconds else { return false }
        guard !isPinned else { return false }
        guard message.alsoSendToChannel != true else { return false }
        guard message.approval == nil else { return false }
        guard message.proactive != true, previous.proactive != true else { return false }
        guard message.internalNote != true, previous.internalNote != true else { return false }
        return true
    }

    static func formatDateDivider(_ unixSec: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard unixSec > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(unixSec))
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        if sameYear {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}
