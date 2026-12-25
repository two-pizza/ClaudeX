import XCTest
@testable import ClaudeXPolicy

/// A stub script stands in for /usr/bin/security; the real Keychain is never read.
final class KeychainTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeXKeychain-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func tool(_ body: String) throws -> URL {
        let url = directory.appendingPathComponent("security-\(UUID())")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
    private func message(_ body: String, timeout: TimeInterval = 20) throws -> String? {
        let tool = try tool(body)
        do { _ = try Keychain.readCredentials(tool: tool, timeout: timeout); return nil }
        catch { return error.localizedDescription }
    }

    func testReadsTheStoredEntry() throws {
        let tool = try tool(#"echo '{"claudeAiOauth":{"accessToken":"fake","subscriptionType":"pro"}}'"#)
        let credentials = try Keychain.readCredentials(tool: tool)
        XCTAssertEqual(credentials.accessToken, "fake")
        XCTAssertEqual(credentials.planLabel, "Pro")
    }

    func testOnlyAMissingEntryMeansNotLoggedIn() throws {
        XCTAssertEqual(try message("exit 44"), "Claude Code is not logged in")
        XCTAssertEqual(try message("exit 128"), "Keychain access denied - allow it in the dialog")
        for code in [1, 36, 51] { XCTAssertEqual(try message("exit \(code)"), "Keychain error \(code)") }
    }

    func testUnansweredDialogTimesOut() throws {
        let started = Date()
        XCTAssertEqual(try message("exec sleep 30", timeout: 0.3), "Keychain timed out - allow it in the dialog")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testFetchDoesNotHoldTheMainThreadWhileTheDialogIsOpen() {
        let answered = DispatchSemaphore(value: 0)
        let done = expectation(description: "fetch completed")
        var readOnMain: Bool?
        ClaudeProvider.fetch(readCredentials: {
            readOnMain = Thread.isMainThread
            _ = answered.wait(timeout: .now() + 5)
            throw UsageError.keychainDenied
        }) { result in
            if case .failure(.keychainDenied) = result {} else { XCTFail("\(result)") }
            done.fulfill()
        }
        answered.signal()   // reached only because fetch returned at once
        wait(for: [done], timeout: 10)
        XCTAssertEqual(readOnMain, false)
    }
}
