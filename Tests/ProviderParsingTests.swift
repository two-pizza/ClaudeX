import XCTest
@testable import ClaudeXPolicy

final class ProviderParsingTests: XCTestCase {
    private var logged: [String] = []
    override func setUp() { logged = [] }

    private func claude(_ json: String) -> Result<ProviderUsage, UsageError> {
        ClaudeProvider.parse(Data(json.utf8), plan: "Max") { logged.append($0) }
    }
    private func codex(_ json: String) -> Result<ProviderUsage, UsageError> {
        CodexProvider.parse(Data(json.utf8)) { logged.append($0) }
    }
    private let session = #"{"kind":"session","group":"session","percent":31,"resets_at":"2026-12-25T18:00:00Z"}"#
    private let fable = #"{"kind":"weekly_scoped","group":"weekly","percent":100,"resets_at":"2026-12-28T17:00:00Z","scope":{"model":{"display_name":"Fable"}}}"#
    private let windows = #""five_hour":{"utilization":31,"resets_at":"2026-12-25T18:00:00Z"},"seven_day":{"utilization":81,"resets_at":"2026-12-28T17:00:00Z"}"#

    func testOneUnreadableLimitDoesNotHideTheOthers() throws {
        for bad in [#"{"kind":"new","group":"weekly","percent":null}"#, #"{"kind":"new","percent":5}"#, "null", "7"] {
            let usage = try claude(#"{"limits":[\#(session),\#(bad),\#(fable)]}"#).get()
            XCTAssertEqual(usage.rows.map(\.title), ["Current session", "Fable"], bad)
            XCTAssertEqual(usage.isPartial, true, bad)
        }
        XCTAssertEqual(logged.count, 4)
        XCTAssertEqual(logged[0], "skipped a limit: null at limits[1].percent")
        XCTAssertEqual(logged[1], "skipped a limit: missing limits[1].group")
    }

    func testFullAnswerIsNotPartial() throws {
        let usage = try claude(#"{\#(windows),"limits":[\#(session),\#(fable)]}"#).get()
        XCTAssertNil(usage.isPartial)
        XCTAssertTrue(logged.isEmpty)
    }

    func testUnreadableLimitsFallBackToTheWindowsOrFail() throws {
        let bad = #"{"kind":"new","percent":null}"#
        XCTAssertEqual(try claude(#"{\#(windows),"limits":[\#(bad)]}"#).get().rows.map(\.percent), [31, 81])
        guard case .failure(.malformedResponse) = claude(#"{"limits":[\#(bad)]}"#) else { return XCTFail() }
    }

    func testUnparsableAnswerLogsThePathButNoBody() {
        guard case .failure(.malformedResponse) = claude(#"{"five_hour":{"utilization":"private"}}"#),
              case .failure(.malformedResponse) = claude("private") else { return XCTFail() }
        XCTAssertEqual(logged, ["could not parse the answer: not a Double at fiveHour.utilization",
                                "could not parse the answer: corrupted data at top level"])
    }

    func testCodexBalanceMayBeAStringANumberOrNonsense() throws {
        for (balance, line) in [(#""12.5""#, "Credits: 12.50 left"), ("12.5", "Credits: 12.50 left"), ("{}", nil), ("null", nil)] {
            let usage = try codex(#"{"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000,"reset_at":1800000000}},"credits":{"has_credits":true,"balance":\#(balance)}}"#).get()
            XCTAssertEqual(usage.rows.map(\.percent), [40], balance)
            XCTAssertEqual(usage.credits, line, balance)
        }
    }

    // An ignored Fable must survive an answer that says nothing about models.
    func testFallbackAnswerKeepsTheIgnoredModel() throws {
        let full = try claude(#"{"limits":[\#(session),\#(fable)]}"#).get()
        let key = try XCTUnwrap(IgnoredWindows.key(provider: "claude", row: full.rows[1]))
        let fallback = try claude("{\(windows)}").get()
        XCTAssertEqual(fallback.rows.map(\.kind), ["session", "weekly_all"])
        XCTAssertEqual(IgnoredWindows.prune([key], freshAnswer: fallback), [key])
        // The same for a full list with an entry that could not be read.
        let skipped = try claude(#"{"limits":[\#(session),{"kind":"weekly_scoped"}]}"#).get()
        XCTAssertEqual(IgnoredWindows.prune([key], freshAnswer: skipped), [key])
        let without = try claude(#"{"limits":[\#(session)]}"#).get()
        XCTAssertEqual(IgnoredWindows.prune([key], freshAnswer: without), [])
    }

    func testFallbackAnswerStillClearsTheSharedWindowsItLists() throws {
        func answer(_ percent: Int) throws -> ProviderUsage {
            try claude(#"{"five_hour":{"utilization":\#(percent),"resets_at":"2026-12-25T18:00:00Z"}}"#).get()
        }
        let key = try XCTUnwrap(IgnoredWindows.key(provider: "claude", row: answer(100).rows[0]))
        XCTAssertEqual(IgnoredWindows.prune([key], freshAnswer: try answer(100)), [key])
        XCTAssertEqual(IgnoredWindows.prune([key], freshAnswer: try answer(2)), [])
    }

    func testAbsurdNumbersAreBounded() throws {
        let c = try claude(#"{"limits":[{"kind":"session","group":"session","percent":1e30},{"kind":"weekly_all","group":"weekly","percent":-5}]}"#).get()
        XCTAssertEqual(c.rows.map(\.percent), [1000, 0])
        let x = try codex(#"{"rate_limit":{"primary_window":{"used_percent":1e30,"limit_window_seconds":1e30,"reset_at":1e30}}}"#).get()
        XCTAssertEqual(x.rows.map(\.percent), [1000])
        XCTAssertNil(x.rows[0].resetsAt)
    }

    func testFormattingSurvivesNumbersThatDoNotFitAnInt() {
        let far = Date(timeIntervalSince1970: 1e30)
        for session in [true, false] {
            let row = UsageRow(title: "W", percent: 1e30, resetsAt: far, isSession: session, isActive: true, isShared: true)
            XCTAssertNotNil(IgnoredWindows.key(provider: "claude", row: row))
            XCTAssertNotNil(ResetText.make(row))
        }
        XCTAssertFalse(CodexWindowName.title(seconds: 1e30).isEmpty)
        XCTAssertEqual(UsagePanelContent.relativeStamp(far, now: Date()), "just now")
        XCTAssertEqual(SafeInt.make(.nan), 0)
        XCTAssertEqual(SafeInt.make(-3.9), -3)
    }
}
