import Foundation

/// Server numbers are not trusted to fit an Int: Int(1e30) traps.
enum SafeInt {
    static func make(_ value: Double) -> Int {
        guard !value.isNaN else { return 0 }
        return Int(min(max(value, -1e15), 1e15))
    }
}

/// The one way a percent is written: the menu bar, the panel and the widget
/// must not disagree by one.
enum PercentText {
    static func make(_ percent: Double) -> String { String(format: "%.0f%%", percent) }
}

/// One limit bar: a usage window with its reset time.
struct UsageRow: Codable, Hashable {
    let title: String
    let percent: Double
    let resetsAt: Date?
    /// Session windows render a relative reset ("resets in 4 h 55 min"),
    /// weekly windows an absolute one ("resets Fri 19:00").
    let isSession: Bool
    let isActive: Bool
    /// The model this window limits ("Fable"), nil otherwise. Optional
    /// fields below keep snapshots written by older versions decodable.
    var model: String? = nil
    /// The server's limit kind. Rows of the Claude fallback carry it too; an
    /// answer that may miss windows is marked by ProviderUsage.isPartial.
    var kind: String? = nil
    /// A window that stops every model: the plain session or All models.
    /// nil for model and surface windows, unknown kinds and old snapshots.
    var isShared: Bool? = nil

    /// A model window at its limit: other models still work, so the user
    /// may take it out of the menu bar until it resets. Raw value, not the
    /// rounded one - 99.6% shows as 100% but still answers.
    var isExhaustedModelWindow: Bool { model != nil && percent >= 100 }

    /// A shared window at its limit: this provider is stopped, but another
    /// provider may still work, so the user may take it out of the ring.
    var isExhaustedSharedWindow: Bool { isShared == true && percent >= 100 }

    var isIgnorable: Bool { isExhaustedModelWindow || isExhaustedSharedWindow }

    /// The name part of an ignore key: the model, or the shared window's title.
    var ignoreName: String { model ?? "shared:\(title)" }
}

/// Windows the user took out of the menu bar until they reset: a model
/// window (the ring and number move to the next window) or a provider's
/// shared window (the provider leaves the ring). A key names one window in
/// one cycle: provider, kind, name and the reset time, so the next cycle
/// warns again even if it is at 100% from the start.
enum IgnoredWindows {
    /// Reset times move by seconds between answers; a new cycle moves by days.
    static let sameCycleTolerance: TimeInterval = 3600

    static func key(provider: String, row: UsageRow) -> String? {
        guard row.isIgnorable else { return nil }
        let reset = row.resetsAt.map { String(SafeInt.make($0.timeIntervalSince1970)) } ?? "-"
        return [provider, row.kind ?? "-", row.ignoreName, reset].joined(separator: "|")
    }

    /// Whether a stored key still names this row: same window, same cycle,
    /// still at its limit. Without a reset time only the percent decides.
    static func matches(_ key: String, provider: String, row: UsageRow) -> Bool {
        guard row.isIgnorable else { return false }
        let parts = key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == provider, parts[1] == (row.kind ?? "-"),
              parts[2] == row.ignoreName else { return false }
        switch (parts[3], row.resetsAt) {
        case ("-", nil): return true
        case (let stored, let resetsAt?):
            guard let seconds = Double(stored) else { return false }
            return abs(resetsAt.timeIntervalSince1970 - seconds) < sameCycleTolerance
        default: return false
        }
    }

    /// Drops this provider's keys that no longer name a window. Call it only
    /// with a provider's fresh successful answer. A full answer confirms every
    /// window; a partial one says nothing about the windows it does not list,
    /// so their keys stay. Other providers' keys are left alone.
    static func prune(_ keys: Set<String>, freshAnswer provider: ProviderUsage) -> Set<String> {
        guard provider.rows.contains(where: { $0.kind != nil }) else { return keys }
        return keys.filter { key in
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4 else { return false }
            guard parts[0] == provider.id else { return true }
            if provider.isPartial == true,
               !provider.rows.contains(where: { ($0.kind ?? "-") == parts[1] && $0.ignoreName == parts[2] }) {
                return true
            }
            return provider.rows.contains { matches(key, provider: provider.id, row: $0) }
        }
    }
}

/// Usage of one provider (Claude or Codex) as shown in the panel.
struct ProviderUsage: Codable, Hashable {
    let id: String
    let title: String
    let plan: String
    let rows: [UsageRow]
    let credits: String?
    /// When these numbers were last fetched successfully. Tracked per provider:
    /// a failed fetch keeps the old numbers AND their old time, so the panel
    /// never says "just now" over data it did not get. Optional so a snapshot
    /// written by 1.2.1 still decodes in the widget.
    var fetchedAt: Date? = nil
    /// True when the answer may not list every window: the Claude fallback
    /// without limits[], or limits[] with an entry this version cannot read.
    var isPartial: Bool? = nil

    var hottestPercent: Double { rows.map(\.percent).max() ?? 0 }
}

/// How close a window is to its limit. The one place for the thresholds:
/// the panel's bars and the menu bar ring colour by the same levels.
enum UsageLevel: Int, Comparable {
    case normal, warning, critical

    init(percent: Double) {
        switch percent {
        case 90...:   self = .critical
        case 75..<90: self = .warning
        default:      self = .normal
        }
    }
    static func < (a: UsageLevel, b: UsageLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Which window stands for a provider in the menu bar.
enum MenuBarWindow: String, CaseIterable {
    /// The busiest window - the one closest to its limit.
    case mostUsed
    /// The 5-hour session when the plan has one, otherwise the busiest window.
    case sessionPreferred
}

/// Which providers the ring summarises.
enum RingSource: String, CaseIterable {
    case all, claude, codex
}

extension ProviderUsage {
    func isIgnored(_ row: UsageRow, _ ignored: Set<String>) -> Bool {
        ignored.contains { IgnoredWindows.matches($0, provider: id, row: row) }
    }

    /// The provider's shared windows at their limit, all ignored: it is
    /// stopped and the user chose to leave it out of the ring. Its own
    /// number still says 100% - the ring is what hid the other provider.
    func isLeftOutOfRing(_ ignored: Set<String>) -> Bool {
        let blocked = rows.filter(\.isExhaustedSharedWindow)
        return !blocked.isEmpty && blocked.allSatisfy { isIgnored($0, ignored) }
    }

    /// The window shown for this provider; nil when there are no windows (no data).
    /// Ignored model windows are skipped. A known shared window at its limit
    /// blocks every model, so it wins over the session preference.
    func shownRow(_ mode: MenuBarWindow, ignoring ignored: Set<String> = []) -> UsageRow? {
        let busiest = { (rows: [UsageRow]) in rows.max { $0.percent < $1.percent } }
        let counted = rows.filter { !($0.isExhaustedModelWindow && isIgnored($0, ignored)) }
        if let blocked = busiest(counted.filter { $0.isShared == true && $0.percent >= 100 }) {
            return blocked
        }
        if mode == .sessionPreferred, let session = busiest(counted.filter(\.isSession)) {
            return session
        }
        return busiest(counted)
    }
}

/// Everything the status item shows, computed in one place so the ring,
/// the numbers and the tooltip never disagree about which window they mean.
struct MenuBarSummary: Equatable {
    /// nil: no data for the ring's providers - a gray empty ring.
    let ringPercent: Double?
    /// The ring's colour. Its length follows the shown window, but a shared
    /// window close to its limit raises the colour even when it is not shown:
    /// a 31% session must not hide a weekly limit at 78%.
    let ringLevel: UsageLevel
    /// One number per provider, "—" where a provider has no windows.
    let parts: [String]
    /// Every window of every provider, the shown one marked.
    let toolTip: String

    static func make(snapshot: CombinedSnapshot, mode: MenuBarWindow, ring: RingSource,
                     ignored: Set<String> = []) -> MenuBarSummary {
        let providers = snapshot.providers
        let parts = providers.map { provider in
            provider.shownRow(mode, ignoring: ignored).map { PercentText.make($0.percent) } ?? "—"
        }
        // A ring source whose provider is hidden or missing falls back to all;
        // providers left out of the ring until reset do not count.
        let counted = snapshot.ringProviders(ignoring: ignored)
        let selected = counted.filter { ring == .all || $0.id == ring.rawValue }
        let ringProviders = selected.isEmpty ? counted : selected
        let ringPercent = ringProviders.compactMap { $0.shownRow(mode, ignoring: ignored)?.percent }.max()
        let shownLevel = UsageLevel(percent: ringPercent ?? 0)
        // Model windows do not count here: other models still work.
        let sharedPercent = ringProviders.flatMap(\.rows).filter { $0.isShared == true }.map(\.percent).max()
        let ringLevel = max(shownLevel, UsageLevel(percent: sharedPercent ?? 0))

        let lines = providers.map { provider -> String in
            guard !provider.rows.isEmpty else { return "\(provider.title): no data" }
            let shown = provider.shownRow(mode, ignoring: ignored)
            let windows = provider.rows.map { row in
                "\(row.title) " + PercentText.make(row.percent)
                    + (row == shown ? " (shown)"
                       : row.isExhaustedModelWindow && provider.isIgnored(row, ignored) ? " (ignored)"
                       : ringLevel > shownLevel && row.isShared == true && UsageLevel(percent: row.percent) == ringLevel
                         && ringProviders.contains(where: { $0.id == provider.id }) ? " (ring color)" : "")
            }.joined(separator: " · ")
                + (counted.contains(where: { $0.id == provider.id }) ? "" : " - left out of the ring")
            let noSession = mode == .sessionPreferred && !provider.rows.contains(where: \.isSession)
            return "\(provider.title): \(windows)" + (noSession ? " - no session window" : "")
        }
        return MenuBarSummary(ringPercent: ringPercent, ringLevel: ringLevel, parts: parts,
                              toolTip: lines.joined(separator: "\n"))
    }
}

/// Codex does not name its windows; they are named here by length.
enum CodexWindowName {
    static func title(seconds: Double) -> String {
        let days = seconds / 86400
        switch seconds {
        case ...0:              return "Window"
        case ...(6 * 3600):     return "Current session"
        case ..<86400:          return "\(SafeInt.make((seconds / 3600).rounded()))-hour window"
        case (86400 * 6)...(86400 * 8): return "Weekly"
        case (86400 * 25)...(86400 * 35): return "Monthly"
        default:                return "\(SafeInt.make(days.rounded()))-day window"
        }
    }
    static func isSession(seconds: Double) -> Bool { seconds > 0 && seconds <= 6 * 3600 }
}

/// "resets in 4 h 18 min" for a session, "resets Sun 17:59" within a week,
/// "resets Nov 25 17:45" further out - a bare weekday would read as this week.
enum ResetText {
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = format
        return f
    }
    private static let weekdayTime = formatter("EEE HH:mm")
    private static let dateTime = formatter("MMM d HH:mm")
    private static let yearDateTime = formatter("MMM d yyyy HH:mm")

    static func make(_ row: UsageRow, now: Date = Date(), timeZone: TimeZone = .current) -> String? {
        guard let resetsAt = row.resetsAt else { return nil }
        let seconds = max(0, resetsAt.timeIntervalSince(now))
        if row.isSession {
            let hours = SafeInt.make(seconds) / 3600
            let minutes = (SafeInt.make(seconds) % 3600) / 60
            return hours > 0 ? "resets in \(hours) h \(minutes) min" : "resets in \(minutes) min"
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let f: DateFormatter
        if seconds < 6 * 86400 { f = weekdayTime }
        else if calendar.component(.year, from: resetsAt) != calendar.component(.year, from: now) { f = yearDateTime }
        else { f = dateTime }
        f.timeZone = timeZone
        return "resets \(f.string(from: resetsAt))"
    }
}

/// Everything the status item needs to render.
struct CombinedSnapshot: Codable, Hashable {
    let providers: [ProviderUsage]
    /// When the last refresh cycle ran, successful or not.
    let fetchedAt: Date

    var headlinePercent: Double { providers.map(\.hottestPercent).max() ?? 0 }

    /// The providers the ring may show: all but those left out until reset.
    /// If nobody else has a number - the other provider was hidden or lost its
    /// data after the click - everyone counts: a true 100% beats "no data".
    func ringProviders(ignoring ignored: Set<String>) -> [ProviderUsage] {
        let staying = providers.filter { !$0.isLeftOutOfRing(ignored) }
        return staying.contains { !$0.rows.isEmpty } ? staying : providers
    }

    /// Leaving a provider out of the ring makes sense only while another
    /// provider stays in it with a number; otherwise the ring reads "no data".
    func canLeaveRing(_ id: String, mode: MenuBarWindow, ignored: Set<String>) -> Bool {
        providers.contains { $0.id != id && !$0.isLeftOutOfRing(ignored)
            && $0.shownRow(mode, ignoring: ignored) != nil }
    }

    /// Time of the newest successful fetch - what the "Updated" line means.
    /// A provider whose own fetch failed is marked stale separately, so a
    /// fresh Claude next to a stale Codex reads correctly on both counts.
    var lastSuccessAt: Date? {
        providers.compactMap(\.fetchedAt).max()
    }
}

#if !WIDGET_TARGET
enum UsageError: LocalizedError {
    case notLoggedIn(String)
    case keychainDenied
    case keychainTimeout
    case keychainFailed(Int32)
    case malformedAuth
    case unauthorized(String)
    case http(Int)
    case transport(String)
    case rateLimited(retryAfter: Date?)
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .notLoggedIn(let tool): return "\(tool) is not logged in"
        case .keychainDenied:        return "Keychain access denied - allow it in the dialog"
        case .keychainTimeout:       return "Keychain timed out - allow it in the dialog"
        case .keychainFailed(let c): return "Keychain error \(c)"
        case .malformedAuth:         return "Could not parse stored credentials"
        case .unauthorized(let fix): return "Token rejected - \(fix)"
        case .http(let code):        return "Server returned \(code)"
        case .transport(let m):      return m
        case .rateLimited:           return "Last request was rate limited"
        case .malformedResponse:     return "Could not parse server response"
        }
    }
}
#endif
