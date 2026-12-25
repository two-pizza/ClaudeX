import XCTest
@testable import ClaudeXPolicy

final class LogTests: XCTestCase {
    func testLogOverTheLimitMovesAsideAndOnlyOneOldFileIsKept() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeXLog-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("ClaudeX.log")
        for line in ["one\n", "two\n", "three\n", "four\n", "five\n"] {
            Log.append(Data(line.utf8), to: log, maxSize: 8)
        }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "five\n")
        XCTAssertEqual(try String(contentsOf: log.appendingPathExtension("1"), encoding: .utf8), "three\nfour\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }
}
