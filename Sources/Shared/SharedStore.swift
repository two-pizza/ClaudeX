import Foundation

/// The bridge between the menu bar app and the widget.
///
/// A widget extension is sandboxed and cannot reach the Keychain, run
/// /usr/bin/security, or read arbitrary files - so it never fetches anything
/// itself. The app writes the latest snapshot into the shared App Group
/// container and asks WidgetKit to reload; the widget only ever reads.
///
/// Only rendered numbers cross this boundary. Tokens never do: a file in the
/// group container is readable by every process carrying the entitlement,
/// which is a far weaker guarantee than the Keychain.
enum SharedStore {

    /// Declared once in the build settings (project.yml) and injected into
    /// both Info.plists, so building under a different Apple Developer team
    /// needs no source edits - only TEAM=XXXXXXXXXX at generate time.
    ///
    /// On macOS the identifier carries the team prefix; on iOS it must not.
    static let appGroup: String = {
        if let declared = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
           !declared.isEmpty, !declared.hasPrefix("$(") {
            return declared
        }
        // Plain ./build.sh produces no Info.plist key; the group is then
        // unavailable anyway and every call below degrades to a no-op.
        return "group.me.andrey.ClaudeX"
    }()

    /// What the widget renders. Errors are carried as text rather than as
    /// UsageError so the widget needs no knowledge of the fetching layer.
    struct Payload: Codable, Hashable {
        var snapshot: CombinedSnapshot
        var errors: [String: String]
        var writtenAt: Date

        /// True when every provider failed and nothing usable came back.
        var isEmpty: Bool { snapshot.providers.isEmpty }

        /// Two widget timeline steps, and twice the longest refresh interval.
        static let staleAfter: TimeInterval = 30 * 60

        /// When the provider's numbers become too old to pass for current,
        /// even with no error recorded: a closed app reports none.
        func staleDate(_ provider: ProviderUsage) -> Date {
            (provider.fetchedAt ?? writtenAt).addingTimeInterval(Self.staleAfter)
        }

        func isStale(_ provider: ProviderUsage, at date: Date) -> Bool {
            errors[provider.id] != nil || date >= staleDate(provider)
        }

        /// When the widget must redraw: now, and as each provider turns stale.
        func redrawDates(from now: Date) -> [Date] {
            [now] + Set(snapshot.providers.map(staleDate)).filter { $0 > now }.sorted()
        }
    }

    private static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    private static var fileURL: URL? {
        containerURL?.appendingPathComponent("usage-snapshot.json")
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Writes the snapshot for the widget. Returns false when the App Group
    /// container is unavailable - which is the normal case for an ad-hoc build
    /// without the entitlement, and must not be treated as an error.
    @discardableResult
    static func write(snapshot: CombinedSnapshot, errors: [String: String]) -> Bool {
        guard let fileURL else { return false }
        return write(snapshot: snapshot, errors: errors, to: fileURL)
    }

    /// Explicit destination for offline round-trip tests; production callers
    /// use the App Group wrapper above.
    @discardableResult
    static func write(snapshot: CombinedSnapshot, errors: [String: String],
                      to fileURL: URL, writtenAt: Date = Date()) -> Bool {
        let payload = Payload(snapshot: snapshot, errors: errors, writtenAt: writtenAt)
        guard let data = try? encoder.encode(payload) else { return false }
        // Atomic: the widget may read while we write.
        return (try? data.write(to: fileURL, options: .atomic)) != nil
    }

    static func read() -> Payload? {
        guard let fileURL else { return nil }
        return read(from: fileURL)
    }

    static func read(from fileURL: URL) -> Payload? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? decoder.decode(Payload.self, from: data)
    }
}
