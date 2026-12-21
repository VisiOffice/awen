import AwenKit
import SwiftUI

// MARK: - Official Awen Vector Mark (`assets/brand/awen-mark-dark.svg` & `awen-loader.svg`)

private struct AwenBodyShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + nx * rect.width, y: rect.minY + ny * rect.height)
        }
        p.move(to: pt(0.43750, 0.07063))
        p.addCurve(to: pt(0.16866, 0.19634), control1: pt(0.33286, 0.08062), control2: pt(0.24179, 0.12321))
        p.addCurve(to: pt(0.04991, 0.58062), control1: pt(0.06741, 0.29768), control2: pt(0.02375, 0.43893))
        p.addCurve(to: pt(0.40009, 0.92446), control1: pt(0.08205, 0.75438), control2: pt(0.22518, 0.89491))
        p.addCurve(to: pt(0.51384, 0.92875), control1: pt(0.43277, 0.93000), control2: pt(0.48652, 0.93205))
        p.addCurve(to: pt(0.64964, 0.88920), control1: pt(0.56804, 0.92223), control2: pt(0.61134, 0.90955))
        p.addLine(to: pt(0.65991, 0.88375))
        p.addLine(to: pt(0.69937, 0.83982))
        p.addCurve(to: pt(0.76116, 0.77098), control1: pt(0.72107, 0.81571), control2: pt(0.74893, 0.78473))
        p.addCurve(to: pt(0.80134, 0.72634), control1: pt(0.77348, 0.75732), control2: pt(0.79152, 0.73723))
        p.addCurve(to: pt(0.90125, 0.61545), control1: pt(0.84491, 0.67821), control2: pt(0.89911, 0.61804))
        p.addLine(to: pt(0.90357, 0.61268))
        p.addLine(to: pt(0.90330, 0.37259))
        p.addCurve(to: pt(0.89500, 0.11205), control1: pt(0.90304, 0.10027), control2: pt(0.90402, 0.13009))
        p.addCurve(to: pt(0.84732, 0.07170), control1: pt(0.88464, 0.09116), control2: pt(0.86866, 0.07768))
        p.addCurve(to: pt(0.74464, 0.07170), control1: pt(0.83848, 0.06920), control2: pt(0.75339, 0.06929))
        p.addCurve(to: pt(0.69063, 0.12634), control1: pt(0.71759, 0.07937), control2: pt(0.69848, 0.09866))
        p.addCurve(to: pt(0.68455, 0.13054), control1: pt(0.68857, 0.13357), control2: pt(0.68875, 0.13339))
        p.addCurve(to: pt(0.51786, 0.07179), control1: pt(0.64295, 0.10214), control2: pt(0.57688, 0.07884))
        p.addCurve(to: pt(0.43750, 0.07063), control1: pt(0.50375, 0.07009), control2: pt(0.45098, 0.06929))
        p.closeSubpath()
        p.move(to: pt(0.49679, 0.28527))
        p.addCurve(to: pt(0.68661, 0.53259), control1: pt(0.61875, 0.29955), control2: pt(0.70491, 0.41179))
        p.addCurve(to: pt(0.45580, 0.71527), control1: pt(0.66973, 0.64375), control2: pt(0.56714, 0.72491))
        p.addCurve(to: pt(0.28857, 0.38795), control1: pt(0.29509, 0.70134), control2: pt(0.20500, 0.52491))
        p.addCurve(to: pt(0.49679, 0.28527), control1: pt(0.33232, 0.31643), control2: pt(0.41491, 0.27571))
        p.closeSubpath()
        return p
    }
}

private struct AwenTailShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + nx * rect.width, y: rect.minY + ny * rect.height)
        }
        p.move(to: pt(0.88884, 0.68045))
        p.addCurve(to: pt(0.77411, 0.80795), control1: pt(0.87062, 0.70018), control2: pt(0.81170, 0.76580))
        p.addCurve(to: pt(0.73866, 0.84768), control1: pt(0.75813, 0.82589), control2: pt(0.74223, 0.84375))
        p.addCurve(to: pt(0.73214, 0.85554), control1: pt(0.73509, 0.85170), control2: pt(0.73214, 0.85518))
        p.addCurve(to: pt(0.79473, 0.89732), control1: pt(0.73205, 0.85911), control2: pt(0.77259, 0.88616))
        p.addCurve(to: pt(0.92125, 0.92902), control1: pt(0.84027, 0.92027), control2: pt(0.89991, 0.93518))
        p.addCurve(to: pt(0.95054, 0.85616), control1: pt(0.95268, 0.91991), control2: pt(0.96732, 0.88348))
        p.addCurve(to: pt(0.94312, 0.84420), control1: pt(0.94893, 0.85348), control2: pt(0.94563, 0.84813))
        p.addCurve(to: pt(0.90991, 0.75982), control1: pt(0.92830, 0.82045), control2: pt(0.91670, 0.79080))
        p.addCurve(to: pt(0.90366, 0.69339), control1: pt(0.90554, 0.73973), control2: pt(0.90429, 0.72661))
        p.addLine(to: pt(0.90312, 0.66482))
        p.addLine(to: pt(0.88884, 0.68045))
        p.closeSubpath()
        return p
    }
}

struct AwenLogoView: View {
    var size: CGFloat = 48
    var showTile: Bool = true
    var animated: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    private var shouldAnimate: Bool { animated && !reduceMotion }

    var body: some View {
        ZStack {
            if showTile {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [AwenTheme.iconTileTop, AwenTheme.iconTileBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    )
            }

            let markSize = showTile ? size * 0.72 : size
            ZStack {
                AwenBodyShape()
                    .fill(Color(hex: 0xF5F7FC), style: FillStyle(eoFill: true))
                    .scaleEffect(shouldAnimate && pulse ? 1.035 : 1.0)
                    .opacity(shouldAnimate ? (pulse ? 1.0 : 0.92) : 1.0)

                AwenTailShape()
                    .fill(AwenTheme.brandOrange)
                    .scaleEffect(shouldAnimate && pulse ? 1.06 : 0.94, anchor: UnitPoint(x: 0.78, y: 0.79))
                    .offset(
                        x: shouldAnimate ? (pulse ? size * 0.015 : -size * 0.015) : 0,
                        y: shouldAnimate ? (pulse ? size * 0.015 : -size * 0.015) : 0
                    )
                    .opacity(shouldAnimate ? (pulse ? 1.0 : 0.72) : 1.0)
            }
            .frame(width: markSize, height: markSize)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Awen")
        .onAppear {
            guard shouldAnimate else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

// MARK: - Deterministic Colored Initials Avatar (1:1 with Web `Avatar.tsx` & Desktop `types.odin`)

enum AwenAvatarStyle {
    static let palette: [Color] = [
        Color(hex: 0x6366F1), // Indigo
        Color(hex: 0x0EA5E9), // Sky
        Color(hex: 0x10B981), // Emerald
        Color(hex: 0xF59E0B), // Amber
        Color(hex: 0xEC4899), // Rose
        Color(hex: 0x8B5CF6), // Violet
        Color(hex: 0x14B8A6), // Teal
        Color(hex: 0xF97316), // Orange
    ]

    /// FNV-1a 32-bit hash matching `avatarColorForName` on Web & Desktop.
    static func color(for name: String) -> Color {
        let input = name.isEmpty ? "?" : name
        var h: UInt32 = 2_166_136_261
        for unit in input.utf16 {
            h ^= UInt32(unit & 0xFF)
            h = h &* 16_777_619
        }
        return palette[Int(h % UInt32(palette.count))]
    }

    static func initials(for name: String?) -> String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "?" }
        let parts = trimmed.split { $0.isWhitespace }
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return "\(first)\(second)".uppercased()
        }
        return String(trimmed.prefix(1)).uppercased()
    }
}

struct ActorAvatarView: View {
    let name: String
    var avatarUrl: String? = nil
    var isAgent: Bool = false
    var size: CGFloat = 34
    var showPresence: Bool = false
    var isOnline: Bool = false
    var isDnd: Bool = false
    var presenceBorderColor: Color = AwenTheme.bgMain

    private var cornerRadius: CGFloat {
        max(6, round(size * 0.28))
    }

    private var initialsFontSize: CGFloat {
        max(10, round(size * 0.38))
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            avatarTile
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            isAgent ? AwenTheme.agentCyan.opacity(0.35) : Color.white.opacity(0.08),
                            lineWidth: isAgent ? 1 : 0.5
                        )
                )

            if showPresence {
                presenceBadge
                    .offset(x: 2, y: 2)
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private var avatarTile: some View {
        if let avatarUrl, let url = URL(string: avatarUrl), url.scheme != nil {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                fallbackTile
            }
        } else {
            fallbackTile
        }
    }

    @ViewBuilder
    private var fallbackTile: some View {
        if isAgent {
            ZStack {
                AwenTheme.agentCyan.opacity(0.16)
                Image(systemName: "cpu")
                    .font(.system(size: max(11, round(size * 0.44)), weight: .semibold))
                    .foregroundStyle(AwenTheme.agentCyan)
            }
        } else {
            ZStack {
                AwenAvatarStyle.color(for: name)
                Text(AwenAvatarStyle.initials(for: name))
                    .font(.system(size: initialsFontSize, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder
    private var presenceBadge: some View {
        let dotSize = max(9, round(size * 0.29))
        if isDnd {
            Image(systemName: "moon.fill")
                .font(.system(size: max(6, dotSize * 0.62), weight: .bold))
                .foregroundStyle(.white)
                .frame(width: dotSize + 2, height: dotSize + 2)
                .background(AwenTheme.amber, in: Circle())
                .overlay(Circle().strokeBorder(presenceBorderColor, lineWidth: 1.5))
        } else {
            Circle()
                .fill(isOnline ? AwenTheme.onlineGreen : AwenTheme.textMuted.opacity(0.65))
                .frame(width: dotSize, height: dotSize)
                .overlay(Circle().strokeBorder(presenceBorderColor, lineWidth: 1.5))
        }
    }
}

// MARK: - Date Divider (`Today`, `Yesterday`, `Dec 16`)

struct TimelineDateDividerView: View {
    let label: String

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(AwenTheme.border)
                .frame(height: 1)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AwenTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(AwenTheme.bgSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(AwenTheme.border, lineWidth: 1))
                .fixedSize()
            Rectangle()
                .fill(AwenTheme.border)
                .frame(height: 1)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Unread Divider ("New messages")

struct TimelineUnreadDividerView: View {
    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(AwenTheme.brandOrange.opacity(0.75))
                .frame(height: 1)
            Text("New messages")
                .font(.caption2.weight(.bold))
                .foregroundStyle(AwenTheme.brandOrange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(AwenTheme.brandOrange.opacity(0.14), in: Capsule())
                .fixedSize()
            Rectangle()
                .fill(AwenTheme.brandOrange.opacity(0.75))
                .frame(height: 1)
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Offline / Reconnecting Status Banner

struct ConnectionStatusBannerView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if !store.isNetworkReachable {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.caption.weight(.semibold))
                Text("Offline — messages will send when reconnected")
                    .font(.caption.weight(.medium))
                Spacer()
            }
            .foregroundStyle(AwenTheme.amber)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(AwenTheme.amber.opacity(0.14))
        } else if store.wsStatus == .connecting {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(AwenTheme.accentHover)
                Text("Reconnecting…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AwenTheme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(AwenTheme.bgSurface)
        }
    }
}

// MARK: - Queued Outgoing Message Row (Offline Queue)

struct QueuedMessageRowView: View {
    @Environment(AppStore.self) private var store
    let item: QueuedOutgoingMessage

    var body: some View {
        let meName = store.me?.displayName ?? "You"
        HStack(alignment: .top, spacing: 10) {
            ActorAvatarView(
                name: meName,
                avatarUrl: store.me?.avatarUrl,
                isAgent: false,
                size: 36,
                showPresence: false
            )
            .opacity(0.65)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(meName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AwenTheme.textPrimary.opacity(0.75))
                    if item.isFailed {
                        Label("Failed to send", systemImage: "exclamationmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AwenTheme.danger)
                    } else {
                        Label("Sending when online…", systemImage: "clock")
                            .font(.caption2)
                            .foregroundStyle(AwenTheme.amber)
                    }
                }

                if !item.body.isEmpty {
                    Text(item.body)
                        .font(.body)
                        .foregroundStyle(AwenTheme.textPrimary.opacity(0.72))
                }

                if item.isFailed {
                    HStack(spacing: 10) {
                        Button("Retry") {
                            Task { await store.retryQueuedMessage(item.id) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(AwenTheme.accent)
                        .controlSize(.mini)

                        Button("Delete", role: .destructive) {
                            store.deleteQueuedMessage(item.id)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(AwenTheme.danger)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Swipe Left to Reply in Thread (with haptic, zero conflict with iOS back-swipe)

private struct SwipeToReplyModifier: ViewModifier {
    let onReply: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var didTriggerHaptic = false

    private let triggerThreshold: CGFloat = 58
    private let maxPull: CGFloat = 76

    func body(content: Content) -> some View {
        ZStack(alignment: .trailing) {
            if dragOffset < -8 {
                let progress = min(1, abs(dragOffset) / triggerThreshold)
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(progress >= 1 ? .white : AwenTheme.accentHover)
                    .frame(width: 30, height: 30)
                    .background(
                        progress >= 1 ? AwenTheme.accent : AwenTheme.bgCard,
                        in: Circle()
                    )
                    .overlay(Circle().strokeBorder(AwenTheme.borderStrong, lineWidth: 1))
                    .scaleEffect(0.75 + 0.25 * progress)
                    .opacity(Double(progress))
                    .padding(.trailing, 8)
            }

            content
                .offset(x: dragOffset)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 22, coordinateSpace: .local)
                .onChanged { value in
                    // Only engage on clearly horizontal leftward drags so vertical scrolling
                    // and the iOS leading-edge back swipe remain completely untouched.
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard dx < 0, abs(dx) > abs(dy) * 1.4 else {
                        if dragOffset != 0 {
                            withAnimation(.snappy(duration: 0.18)) { dragOffset = 0 }
                        }
                        return
                    }
                    let clamped = max(-maxPull, dx * 0.72)
                    dragOffset = clamped
                    if abs(clamped) >= triggerThreshold && !didTriggerHaptic {
                        didTriggerHaptic = true
                        #if os(iOS)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        #endif
                    } else if abs(clamped) < triggerThreshold {
                        didTriggerHaptic = false
                    }
                }
                .onEnded { _ in
                    let shouldOpen = abs(dragOffset) >= triggerThreshold
                    withAnimation(.snappy(duration: 0.22)) {
                        dragOffset = 0
                    }
                    didTriggerHaptic = false
                    if shouldOpen {
                        onReply()
                    }
                }
        )
    }
}

extension View {
    func swipeToReply(action: @escaping () -> Void) -> some View {
        modifier(SwipeToReplyModifier(onReply: action))
    }
}
