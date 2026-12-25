import XCTest
@testable import ClaudeXPolicy

final class IgnoredWindowsTests: XCTestCase {
    private let friday = Date(timeIntervalSince1970: 1_796_403_599)   // a weekly reset
    private func shared(_ title: String, _ percent: Double, session: Bool = false, kind: String? = nil) -> UsageRow {
        UsageRow(title: title, percent: percent, resetsAt: nil, isSession: session, isActive: true,
                 kind: kind ?? (session ? "session" : "weekly_all"), isShared: true)
    }
    private func fable(_ percent: Double, resets: Date?, kind: String? = "weekly_model") -> UsageRow {
        UsageRow(title: "Fable", percent: percent, resetsAt: resets, isSession: false, isActive: true,
                 model: "Fable", kind: kind)
    }
    private func snapshot(_ claude: [UsageRow], codex: [UsageRow]? = nil) -> CombinedSnapshot {
        var providers = [ProviderUsage(id: "claude", title: "Claude", plan: "", rows: claude, credits: nil)]
        if let codex { providers.append(ProviderUsage(id: "codex", title: "Codex", plan: "", rows: codex, credits: nil)) }
        return CombinedSnapshot(providers: providers, fetchedAt: Date())
    }
    private var fableKey: String { IgnoredWindows.key(provider: "claude", row: fable(100, resets: friday))! }
    // The screenshot of 2026-12-02: Fable at its limit, other models still work.
    private var andrey: CombinedSnapshot {
        snapshot([shared("Current session", 19, session: true), shared("All models", 81),
                  fable(100, resets: friday)],
                 codex: [UsageRow(title: "Weekly", percent: 2, resetsAt: nil, isSession: false, isActive: true)])
    }

    func testWithoutIgnoreTheExhaustedModelColoursTheRing() {
        let s = MenuBarSummary.make(snapshot: andrey, mode: .mostUsed, ring: .all)
        XCTAssertEqual(s.parts, ["100%", "2%"])
        XCTAssertEqual(s.ringPercent, 100)
    }

    func testIgnoredModelFallsBackToNextWindow() {
        let most = MenuBarSummary.make(snapshot: andrey, mode: .mostUsed, ring: .all, ignored: [fableKey])
        XCTAssertEqual(most.parts, ["81%", "2%"])
        XCTAssertEqual(most.ringPercent, 81)
        XCTAssertTrue(most.toolTip.contains("All models 81% (shown) · Fable 100% (ignored)"))
        let session = MenuBarSummary.make(snapshot: andrey, mode: .sessionPreferred, ring: .claude, ignored: [fableKey])
        XCTAssertEqual(session.parts, ["19%", "2%"])
        XCTAssertEqual(session.ringPercent, 19)
    }

    // 2026-12-25: a 31% Codex session kept the ring blue over a 78% weekly limit.
    func testHiddenSharedWindowRaisesTheRingColour() {
        let snap = snapshot([shared("All models", 42), fable(95, resets: friday)],
                            codex: [shared("Current session", 31, session: true), shared("Weekly", 78)])
        let s = MenuBarSummary.make(snapshot: snap, mode: .sessionPreferred, ring: .codex)
        XCTAssertEqual(s.ringPercent, 31)
        XCTAssertEqual(s.ringLevel, .warning)
        XCTAssertTrue(s.toolTip.contains("Current session 31% (shown) · Weekly 78% (ring color)"))
        // The colour follows the ring's own providers only.
        let calm = snapshot([shared("Current session", 10, session: true), shared("All models", 42)],
                            codex: snap.providers[1].rows)
        XCTAssertEqual(MenuBarSummary.make(snapshot: calm, mode: .sessionPreferred, ring: .claude).ringLevel, .normal)
        XCTAssertEqual(MenuBarSummary.make(snapshot: calm, mode: .sessionPreferred, ring: .all).ringLevel, .warning)
    }

    func testRingColourWithoutDataOldSnapshotsAndMostUsed() {
        let empty = MenuBarSummary.make(snapshot: snapshot([]), mode: .sessionPreferred, ring: .all)
        XCTAssertNil(empty.ringPercent)
        XCTAssertEqual(empty.ringLevel, .normal)
        // Rows from an old snapshot do not say whether they are shared: only the shown one counts.
        let old = [UsageRow(title: "Current session", percent: 10, resetsAt: nil, isSession: true, isActive: true),
                   UsageRow(title: "All models", percent: 95, resetsAt: nil, isSession: false, isActive: true)]
        XCTAssertEqual(MenuBarSummary.make(snapshot: snapshot(old), mode: .sessionPreferred, ring: .all).ringLevel, .normal)
        // Most used already shows the busiest window: same colour as before, no mark.
        let most = MenuBarSummary.make(snapshot: snapshot([shared("Current session", 31, session: true),
                                                           shared("Weekly", 78)]), mode: .mostUsed, ring: .all)
        XCTAssertEqual(most.ringPercent, 78)
        XCTAssertEqual(most.ringLevel, .warning)
        XCTAssertFalse(most.toolTip.contains("(ring color)"))
    }

    func testRingColourEdges() {
        func level(_ rows: [UsageRow]) -> UsageLevel {
            MenuBarSummary.make(snapshot: snapshot(rows), mode: .sessionPreferred, ring: .all).ringLevel
        }
        let idle = shared("Current session", 0, session: true)
        XCTAssertEqual(level([idle, shared("All models", 74.9)]), .normal)
        XCTAssertEqual(level([idle, shared("All models", 75)]), .warning)
        XCTAssertEqual(level([idle, shared("All models", 90)]), .critical)
        // A hidden model window does not colour the ring: other models work.
        XCTAssertEqual(level([idle, fable(95, resets: friday)]), .normal)
        // The shown window's own level still counts.
        XCTAssertEqual(level([shared("Current session", 92, session: true), shared("All models", 78)]), .critical)
    }

    func testOnlyExhaustedWindowsCanBeIgnored() {
        XCTAssertNotNil(IgnoredWindows.key(provider: "claude", row: fable(100, resets: friday)))
        XCTAssertNil(IgnoredWindows.key(provider: "claude", row: fable(99.6, resets: friday)))   // shows 100%, still answers
        XCTAssertNil(IgnoredWindows.key(provider: "claude", row: shared("All models", 99.6)))
        // A shared window at its limit takes the provider out of the ring,
        // but never hides it inside its own number.
        let allKey = IgnoredWindows.key(provider: "claude", row: shared("All models", 100))!
        let stopped = snapshot([shared("Current session", 19, session: true), shared("All models", 100)],
                               codex: [UsageRow(title: "Weekly", percent: 2, resetsAt: nil, isSession: false, isActive: true)])
        let s = MenuBarSummary.make(snapshot: stopped, mode: .sessionPreferred, ring: .all, ignored: [allKey])
        XCTAssertEqual(s.parts, ["100%", "2%"])
        XCTAssertEqual(s.ringPercent, 2)
        XCTAssertEqual(s.ringLevel, .normal)   // the left-out provider does not colour the ring either
        XCTAssertFalse(s.toolTip.contains("(ring color)"))
        let below = snapshot([shared("All models", 50), fable(99.6, resets: friday)])
        XCTAssertEqual(MenuBarSummary.make(snapshot: below, mode: .mostUsed, ring: .all, ignored: [fableKey]).ringPercent, 99.6)
    }

    func testNewCycleAtLimitWarnsAgain() {
        // 100% -> 100% with a reset a week later: the old key must not hide it.
        let nextWeek = snapshot([shared("All models", 81), fable(100, resets: friday.addingTimeInterval(7 * 86400))])
        XCTAssertEqual(MenuBarSummary.make(snapshot: nextWeek, mode: .mostUsed, ring: .all, ignored: [fableKey]).ringPercent, 100)
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: nextWeek.providers[0]), [])
        // Seconds of drift in the reset time are the same cycle.
        let drift = snapshot([shared("All models", 81), fable(100, resets: friday.addingTimeInterval(1))])
        XCTAssertEqual(MenuBarSummary.make(snapshot: drift, mode: .mostUsed, ring: .all, ignored: [fableKey]).ringPercent, 81)
    }

    func testTwoExhaustedWindowsOfOneModelAreSeparate() {
        let weekly = fable(100, resets: friday)
        let session = UsageRow(title: "Fable", percent: 100, resetsAt: friday.addingTimeInterval(-3 * 86400),
                               isSession: true, isActive: true, model: "Fable", kind: "session")
        let snap = snapshot([shared("All models", 60), weekly, session])
        let s = MenuBarSummary.make(snapshot: snap, mode: .mostUsed, ring: .all, ignored: [fableKey])
        XCTAssertEqual(s.ringPercent, 100)   // the session window of Fable still shows
        XCTAssertTrue(s.toolTip.contains("Fable 100% (ignored) · Fable 100% (shown)"))
    }

    func testNoResetTimeFallsBackToPercent() {
        let key = IgnoredWindows.key(provider: "claude", row: fable(100, resets: nil))!
        XCTAssertTrue(IgnoredWindows.matches(key, provider: "claude", row: fable(100, resets: nil)))
        XCTAssertFalse(IgnoredWindows.matches(key, provider: "claude", row: fable(40, resets: nil)))
        XCTAssertFalse(IgnoredWindows.matches(key, provider: "claude", row: fable(100, resets: friday)))
    }

    private func claude(_ rows: [UsageRow]) -> ProviderUsage {
        ProviderUsage(id: "claude", title: "Claude", plan: "", rows: rows, credits: nil)
    }

    func testPruneDropsAfterResetOrDisappearanceInFullAnswer() {
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: andrey.providers[0]), [fableKey])
        let reset = claude([shared("All models", 81), fable(0, resets: friday.addingTimeInterval(7 * 86400))])
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: reset), [])
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: claude([shared("All models", 81)])), [])
        XCTAssertEqual(IgnoredWindows.prune(["garbage"], freshAnswer: andrey.providers[0]), [])
    }

    func testPruneTouchesOnlyTheAnsweringProvider() {
        // Codex answers first: Claude's key stays whatever Codex says.
        let codex = ProviderUsage(id: "codex", title: "Codex", plan: "", rows: [
            UsageRow(title: "Weekly", percent: 2, resetsAt: nil, isSession: false, isActive: true,
                     kind: "weekly", isShared: true)], credits: nil)
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: codex), [fableKey])
    }

    func testPruneKeepsKeyWithoutAFullAnswer() {
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: claude([])), [fableKey])
        // Fresh fallback fiveHour/sevenDay: shared windows, no kind.
        let fallback = claude([UsageRow(title: "All models", percent: 81, resetsAt: nil, isSession: false,
                                        isActive: true, isShared: true)])
        XCTAssertEqual(IgnoredWindows.prune([fableKey], freshAnswer: fallback), [fableKey])
    }

    func testCodexSharedWindowAtLimitWinsInBothModes() {
        let codex = ProviderUsage(id: "codex", title: "Codex", plan: "", rows: [
            UsageRow(title: "Current session", percent: 19, resetsAt: nil, isSession: true, isActive: true, isShared: true),
            UsageRow(title: "Weekly", percent: 100, resetsAt: nil, isSession: false, isActive: true, isShared: true)
        ], credits: nil)
        let snap = CombinedSnapshot(providers: [codex], fetchedAt: Date())
        for mode in MenuBarWindow.allCases {
            let s = MenuBarSummary.make(snapshot: snap, mode: mode, ring: .codex)
            XCTAssertEqual(s.parts, ["100%"], "\(mode)")
            XCTAssertEqual(s.ringPercent, 100, "\(mode)")
        }
    }

    func testSharedWindowAtLimitWinsEvenWhenSessionPreferred() {
        let blocked = snapshot([shared("Current session", 19, session: true), shared("All models", 100),
                                fable(100, resets: friday)])
        let s = MenuBarSummary.make(snapshot: blocked, mode: .sessionPreferred, ring: .all, ignored: [fableKey])
        XCTAssertEqual(s.parts, ["100%"])
        XCTAssertEqual(s.ringPercent, 100)
    }

    func testOnlyKnownSharedWindowsBeatTheSession() {
        // An old cached row, a surface window and an unknown kind are not shared.
        let rows = [
            UsageRow(title: "Fable", percent: 100, resetsAt: friday, isSession: false, isActive: true),
            UsageRow(title: "Claude Code", percent: 100, resetsAt: nil, isSession: false, isActive: true, kind: "weekly_surface"),
            UsageRow(title: "Something New", percent: 100, resetsAt: nil, isSession: false, isActive: true, kind: "new_kind"),
        ]
        let snap = snapshot([shared("Current session", 19, session: true)] + rows)
        XCTAssertEqual(MenuBarSummary.make(snapshot: snap, mode: .sessionPreferred, ring: .all).ringPercent, 19)
        XCTAssertEqual(MenuBarSummary.make(snapshot: snap, mode: .mostUsed, ring: .all).ringPercent, 100)
    }

    func testPanelNotesIgnoredWindow() {
        let items = UsagePanelContent.make(snapshot: andrey, errors: [:], statuses: [:], now: Date(), ignored: [fableKey])
        XCTAssertTrue(items.contains(.note("Fable ignored in menu bar until reset")))
        XCTAssertFalse(UsagePanelContent.make(snapshot: andrey, errors: [:], statuses: [:], now: Date())
            .contains(.note("Fable ignored in menu bar until reset")))
    }

    func testOldSnapshotWithoutNewFieldsStillDecodes() throws {
        let json = #"{"title":"Fable","percent":100,"isSession":false,"isActive":true}"#
        let decoded = try JSONDecoder().decode(UsageRow.self, from: Data(json.utf8))
        XCTAssertNil(decoded.model)
        XCTAssertNil(decoded.kind)
        XCTAssertNil(decoded.isShared)
        XCTAssertFalse(decoded.isExhaustedModelWindow)
    }

    // 2026-12-10: Codex session at 100% hid Claude's state behind a red ring.
    private func codexRow(_ title: String, _ percent: Double, session: Bool, resets: Date?) -> UsageRow {
        UsageRow(title: title, percent: percent, resetsAt: resets, isSession: session, isActive: true,
                 kind: session ? "primary" : "secondary", isShared: true)
    }
    private var codexOut: CombinedSnapshot {
        CombinedSnapshot(providers: [
            claude([shared("All models", 23), fable(38, resets: friday)]),
            ProviderUsage(id: "codex", title: "Codex", plan: "", rows: [
                codexRow("Current session", 100, session: true, resets: friday),
                codexRow("Weekly", 91, session: false, resets: friday.addingTimeInterval(2 * 86400))], credits: nil)
        ], fetchedAt: Date())
    }
    private var codexKey: String { IgnoredWindows.key(provider: "codex", row: codexOut.providers[1].rows[0])! }

    func testExhaustedProviderCanLeaveTheRing() {
        let before = MenuBarSummary.make(snapshot: codexOut, mode: .mostUsed, ring: .all)
        XCTAssertEqual(before.ringPercent, 100)
        let after = MenuBarSummary.make(snapshot: codexOut, mode: .mostUsed, ring: .all, ignored: [codexKey])
        XCTAssertEqual(after.ringPercent, 38)                 // Claude's state again
        XCTAssertEqual(after.parts, ["38%", "100%"])          // Codex's own number stays true
        XCTAssertTrue(after.toolTip.contains("Codex: Current session 100% (shown) · Weekly 91% - left out of the ring"))
        // Ring = Codex with Codex left out falls back to the others.
        XCTAssertEqual(MenuBarSummary.make(snapshot: codexOut, mode: .mostUsed, ring: .codex, ignored: [codexKey]).ringPercent, 38)
    }

    func testProviderLeavesTheRingOnlyWhileAnotherStaysIn() {
        XCTAssertTrue(codexOut.canLeaveRing("codex", mode: .mostUsed, ignored: []))
        // Codex alone: leaving would empty the ring.
        let alone = CombinedSnapshot(providers: [codexOut.providers[1]], fetchedAt: Date())
        XCTAssertFalse(alone.canLeaveRing("codex", mode: .mostUsed, ignored: []))
        // Claude already out: Codex cannot leave too.
        let claudeOut = ProviderUsage(id: "claude", title: "Claude", plan: "",
                                      rows: [shared("Current session", 100, session: true, kind: "session")], credits: nil)
        let both = CombinedSnapshot(providers: [claudeOut, codexOut.providers[1]], fetchedAt: Date())
        let claudeKey = IgnoredWindows.key(provider: "claude", row: claudeOut.rows[0])!
        XCTAssertFalse(both.canLeaveRing("codex", mode: .mostUsed, ignored: [claudeKey]))
    }

    func testProviderReturnsWhenAnotherSharedWindowHitsTheLimit() {
        var snap = codexOut
        let codex = ProviderUsage(id: "codex", title: "Codex", plan: "", rows: [
            codexRow("Current session", 100, session: true, resets: friday),
            codexRow("Weekly", 100, session: false, resets: friday.addingTimeInterval(2 * 86400))], credits: nil)
        snap = CombinedSnapshot(providers: [snap.providers[0], codex], fetchedAt: Date())
        XCTAssertFalse(codex.isLeftOutOfRing([codexKey]))
        XCTAssertEqual(MenuBarSummary.make(snapshot: snap, mode: .mostUsed, ring: .all, ignored: [codexKey]).ringPercent, 100)
    }

    func testProviderKeyClearsAfterReset() {
        let reset = ProviderUsage(id: "codex", title: "Codex", plan: "", rows: [
            codexRow("Current session", 4, session: true, resets: friday.addingTimeInterval(5 * 3600)),
            codexRow("Weekly", 91, session: false, resets: friday.addingTimeInterval(2 * 86400))], credits: nil)
        XCTAssertEqual(IgnoredWindows.prune([codexKey, fableKey], freshAnswer: reset), [fableKey])
        XCTAssertEqual(IgnoredWindows.prune([codexKey], freshAnswer: codexOut.providers[1]), [codexKey])
    }

    func testPanelNotesProviderLeftOut() {
        let items = UsagePanelContent.make(snapshot: codexOut, errors: [:], statuses: [:], now: Date(), ignored: [codexKey])
        XCTAssertTrue(items.contains(.note("Codex left out of the ring until reset")))
        XCTAssertFalse(items.contains(.note("Current session ignored in menu bar until reset")))
    }

    func testRingNeverGoesEmptyBecauseTheOtherProviderLeft() {
        // Codex was left out of the ring, then Claude was hidden or lost its windows.
        let codex = codexOut.providers[1]
        for providers in [[codex], [claude([]), codex]] {
            let snap = CombinedSnapshot(providers: providers, fetchedAt: Date())
            let s = MenuBarSummary.make(snapshot: snap, mode: .mostUsed, ring: .all, ignored: [codexKey])
            XCTAssertEqual(s.ringPercent, 100)
            XCTAssertEqual(s.ringLevel, .critical)
            XCTAssertFalse(s.toolTip.contains("left out of the ring"))
            let panel = UsagePanelContent.make(snapshot: snap, errors: [:], statuses: [:], now: Date(), ignored: [codexKey])
            XCTAssertFalse(panel.contains(.note("Codex left out of the ring until reset")))
        }
    }
}
