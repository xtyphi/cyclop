import SwiftUI

/// Claude, Codex and Command Code side by side, kept small: one line per
/// window — name, bar, what is left, when it fills up again. A gauge reads as
/// fuel: the bar is what remains, not what was spent.
struct LimitsPane: View {
    @ObservedObject var limits: LimitsStore

    var body: some View {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 2)
    }

    private func card(name: String, chip: String?, snapshot: LimitsStore.Snapshot, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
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
                    Text(note)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                }
            }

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
                    balanceRow(balance, renews: snapshot.renews)
                }
                if let failure = snapshot.failure {
                    Text(failure)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.surface)
        )
    }

    /// `5 h  ━━━━━──  53%  2 h 57 m`: one line, bar in the middle.
    private func row(label: String, window: LimitsStore.Window) -> some View {
        let remaining = window.remainingPercent
        let low = remaining <= 10
        let tint = low ? Color.orange : Color.white.opacity(0.9)
        return HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Theme.tertiary)
                .frame(width: 26, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.surfaceHover)
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(remaining) / 100)
                }
            }
            .frame(height: 3)
            Text("\(remaining)%")
                .font(.system(size: Theme.footnote, weight: .semibold).monospacedDigit())
                .rollingNumber(remaining)
                .foregroundStyle(low ? Color.orange : .white)
                .frame(width: 34, alignment: .trailing)
            Text(shortReset(window.resetsAt))
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.tertiary)
                .lineLimit(1)
                .frame(width: 46, alignment: .trailing)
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
