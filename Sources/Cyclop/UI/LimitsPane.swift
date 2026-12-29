import SwiftUI

/// Claude, Codex and Command Code side by side, Antigravity with its two
/// pools in a band under them. Each window is a name, what is left, when it
/// fills up again, and a bar under the three. A gauge reads as fuel: the bar
/// is what remains, not what was spent.
struct LimitsPane: View {
    @ObservedObject var limits: LimitsStore

    var body: some View {
        VStack(spacing: 8) {
            subscriptions
            antigravityCard
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 2)
    }

    private var subscriptions: some View {
        HStack(alignment: .top, spacing: 8) {
            card(
                name: "Claude",
                chip: nil,
                snapshot: limits.claude,
                note: limits.claude.updatedAt.map(updatedPhrase)
            )
            card(
                name: "Codex",
                chip: limits.codex.plan,
                snapshot: limits.codex,
                note: limits.isLoadingCodex && limits.codex.updatedAt == nil ? localized("Loading…") : nil
            )
            card(
                name: "Command Code",
                chip: limits.commandCode.plan,
                snapshot: limits.commandCode,
                note: nil
            )
        }
        // The three end on one line, as tall as the tallest of them.
        .fixedSize(horizontal: false, vertical: true)
    }

    private var antigravityCard: some View {
        let pools = limits.antigravity
        // Before the first answer the message stands in the body, so the
        // header only says that one is on the way.
        let note = pools.updatedAt.map { pools.failure ?? updatedPhrase($0) }
            ?? (limits.isLoadingAntigravity ? localized("Loading…") : nil)
        return VStack(alignment: .leading, spacing: 7) {
            header(name: "Antigravity", chip: nil, note: note, retryable: pools.failure != nil && !limits.isLoadingAntigravity)
            if pools.updatedAt == nil {
                Text(pools.failure ?? localized("No data yet"))
                    .font(.system(size: Theme.caption))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
            } else {
                HStack(alignment: .top, spacing: 18) {
                    pool("Gemini", pools.gemini)
                    pool("Claude + GPT", pools.thirdParty)
                }
            }
        }
        .modifier(CardSurface())
    }

    private func pool(_ name: String, _ snapshot: LimitsStore.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
            if let session = snapshot.session {
                row(label: localized("5 h"), window: session.current(at: limits.now))
            }
            if let week = snapshot.week {
                row(label: localized("Week"), window: week.current(at: limits.now))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func header(name: String, chip: String?, note: String?, retryable: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.system(size: Theme.footnote, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if let chip {
                Text(chip)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Theme.surfaceHover))
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            if let note {
                if retryable {
                    Button(action: { limits.retryNow() }) {
                        HStack(spacing: 4) {
                            Text(note)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(Theme.tertiary)
                                .lineLimit(1)
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Theme.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(note)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func card(name: String, chip: String?, snapshot: LimitsStore.Snapshot, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            header(name: name, chip: chip, note: note)

            if snapshot.session == nil, snapshot.week == nil, snapshot.balance == nil {
                Text(snapshot.failure ?? localized("No data yet"))
                    .font(.system(size: Theme.caption))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if let session = snapshot.session {
                    row(label: localized("5 h"), window: session.current(at: limits.now))
                }
                if let week = snapshot.week {
                    row(label: localized("Week"), window: week.current(at: limits.now))
                }
                if let balance = snapshot.balance {
                    // A failure takes the renewal's line: the panel is cut
                    // to this height and has no room for both.
                    balanceRow(balance, renews: snapshot.failure == nil ? snapshot.renews : nil)
                }
                if let failure = snapshot.failure {
                    Button(action: { limits.retryNow() }) {
                        HStack(spacing: 4) {
                            Text(failure)
                                .font(.system(size: 9))
                                .foregroundStyle(Theme.tertiary)
                                .lineLimit(1)
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(Theme.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .modifier(CardSurface(fillsHeight: true))
    }

    /// Name, reset and percentage on one line, the bar across the whole card
    /// under them: squeezed between the three, in a card a third of the panel
    /// wide, the bar was a dash.
    private func row(label: String, window: LimitsStore.Window) -> some View {
        let remaining = window.remainingPercent
        let low = remaining <= 10
        let tint = low ? Color.orange : Color.white.opacity(0.9)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text(shortReset(window.resetsAt))
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                Text("\(remaining)%")
                    .font(.system(size: Theme.footnote, weight: .semibold).monospacedDigit())
                    .rollingNumber(remaining)
                    .foregroundStyle(low ? Color.orange : .white)
                    .frame(width: 34, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.surfaceHover)
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(remaining) / 100)
                }
            }
            .frame(height: 3)
        }
    }

    private func balanceRow(_ balance: String, renews: Date?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(localized("Credits"))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Theme.tertiary)
                Spacer(minLength: 2)
                Text(balance)
                    .font(.system(size: Theme.footnote, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
            if let renews {
                let days = max(0, Int((renews.timeIntervalSince(limits.now) / 86_400).rounded(.up)))
                Text(localized("renews in %d d", days))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Wording

    /// `2 h 57 m`, `3 d`, `now`: the shortest thing that still reads as a time.
    private func shortReset(_ date: Date?) -> String {
        guard let date else { return localized("Full") }
        let minutes = Int((date.timeIntervalSince(limits.now) / 60).rounded(.up))
        if minutes <= 0 { return localized("any moment") }
        if minutes < 60 { return localized("%d m", minutes) }
        if minutes < 24 * 60 {
            let hours = minutes / 60, rest = minutes % 60
            return rest == 0 ? localized("%d h", hours) : localized("%d h %d m", hours, rest)
        }
        let days = minutes / (24 * 60), hours = (minutes / 60) % 24
        return hours == 0 ? localized("%d d", days) : localized("%d d %d h", days, hours)
    }

    private func updatedPhrase(_ date: Date) -> String {
        let minutes = Int(limits.now.timeIntervalSince(date) / 60)
        if minutes < 1 { return localized("just now") }
        if minutes < 60 { return localized("%d min ago", minutes) }
        let hours = minutes / 60
        if hours < 24 { return localized("%d h ago", hours) }
        return localized("%d d ago", hours / 24)
    }
}

private struct CardSurface: ViewModifier {
    var fillsHeight = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.surface)
            )
    }
}
