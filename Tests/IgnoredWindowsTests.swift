import XCTest
@testable import ClaudeXPolicy

final class IgnoredWindowsTests: XCTestCase {
    private func row(_ title: String, _ percent: Double, session: Bool = false, model: String? = nil) -> UsageRow {
        UsageRow(title: title, percent: percent, resetsAt: nil, isSession: session, isActive: true, model: model)
    }
    private func snapshot(_ claude: [UsageRow], codex: [UsageRow]? = nil) -> CombinedSnapshot {
        var providers = [ProviderUsage(id: "claude", title: "Claude", plan: "", rows: claude, credits: nil)]
        if let codex { providers.append(ProviderUsage(id: "codex", title: "Codex", plan: "", rows: codex, credits: nil)) }
        return CombinedSnapshot(providers: providers, fetchedAt: Date())
    }
    private let fable = IgnoredWindows.key(provider: "claude", model: "Fable")
    // The screenshot of 2026-12-02: Fable at its limit, other models still work.
    private var andrey: CombinedSnapshot {
        snapshot([row("Current session", 19, session: true), row("All models", 81),
                  row("Fable", 100, model: "Fable")], codex: [row("Weekly", 2)])
    }

    func testWithoutIgnoreTheExhaustedModelColoursTheRing() {
        let s = MenuBarSummary.make(snapshot: andrey, mode: .mostUsed, ring: .all)
        XCTAssertEqual(s.parts, ["100%", "2%"])
        XCTAssertEqual(s.ringPercent, 100)
    }

    func testIgnoredModelFallsBackToNextWindow() {
        let most = MenuBarSummary.make(snapshot: andrey, mode: .mostUsed, ring: .all, ignored: [fable])
        XCTAssertEqual(most.parts, ["81%", "2%"])
        XCTAssertEqual(most.ringPercent, 81)
        XCTAssertTrue(most.toolTip.contains("All models 81% (shown) · Fable 100% (ignored)"))
        let session = MenuBarSummary.make(snapshot: andrey, mode: .sessionPreferred, ring: .claude, ignored: [fable])
        XCTAssertEqual(session.parts, ["19%", "2%"])
        XCTAssertEqual(session.ringPercent, 19)
    }

    func testOnlyExhaustedModelWindowsCanBeIgnored() {
        XCTAssertTrue(row("Fable", 100, model: "Fable").isExhaustedModelWindow)
        XCTAssertFalse(row("Fable", 99.6, model: "Fable").isExhaustedModelWindow)   // shows 100%, still answers
        XCTAssertFalse(row("All models", 100).isExhaustedModelWindow)
        XCTAssertFalse(row("Current session", 100, session: true).isExhaustedModelWindow)
        let below = snapshot([row("All models", 50), row("Fable", 99.6, model: "Fable")])
        XCTAssertEqual(MenuBarSummary.make(snapshot: below, mode: .mostUsed, ring: .all, ignored: [fable]).ringPercent, 99.6)
    }

    func testSharedWindowAtLimitWinsEvenWhenSessionPreferred() {
        let blocked = snapshot([row("Current session", 19, session: true), row("All models", 100),
                                row("Fable", 100, model: "Fable")])
        let s = MenuBarSummary.make(snapshot: blocked, mode: .sessionPreferred, ring: .all, ignored: [fable])
        XCTAssertEqual(s.parts, ["100%"])
        XCTAssertEqual(s.ringPercent, 100)
    }

    func testPruneKeepsWhileExhaustedAndDropsAfterReset() {
        XCTAssertEqual(IgnoredWindows.prune([fable], snapshot: andrey), [fable])
        let reset = snapshot([row("All models", 81), row("Fable", 0, model: "Fable")])
        XCTAssertEqual(IgnoredWindows.prune([fable], snapshot: reset), [])
        let gone = snapshot([row("All models", 81)])
        XCTAssertEqual(IgnoredWindows.prune([fable], snapshot: gone), [])
        XCTAssertEqual(IgnoredWindows.prune(["garbage"], snapshot: andrey), [])
    }

    func testPruneKeepsKeyWhenProviderHasNoData() {
        let empty = CombinedSnapshot(providers: [], fetchedAt: Date())
        XCTAssertEqual(IgnoredWindows.prune([fable], snapshot: empty), [fable])
        XCTAssertEqual(IgnoredWindows.prune([fable], snapshot: snapshot([])), [fable])
    }

    func testPanelNotesIgnoredWindow() {
        let items = UsagePanelContent.make(snapshot: andrey, errors: [:], statuses: [:], now: Date(), ignored: [fable])
        XCTAssertTrue(items.contains(.note("Fable ignored in menu bar until reset")))
        XCTAssertFalse(UsagePanelContent.make(snapshot: andrey, errors: [:], statuses: [:], now: Date())
            .contains(.note("Fable ignored in menu bar until reset")))
    }

    func testOldSnapshotWithoutModelStillDecodes() throws {
        let json = #"{"title":"Fable","percent":100,"isSession":false,"isActive":true}"#
        let decoded = try JSONDecoder().decode(UsageRow.self, from: Data(json.utf8))
        XCTAssertNil(decoded.model)
        XCTAssertFalse(decoded.isExhaustedModelWindow)
    }
}
