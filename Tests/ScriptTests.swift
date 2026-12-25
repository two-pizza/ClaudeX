import XCTest

/// Runs copies of build.sh and release.sh in a temporary folder with a
/// temporary HOME. Every tool that compiles, signs, uploads, stops or opens
/// something is a stub, so nothing outside that folder is touched.
final class ScriptTests: XCTestCase {
    private let files = FileManager.default
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private var installed: URL { home.appendingPathComponent("Applications/ClaudeX.app") }
    private var binary: URL { installed.appendingPathComponent("Contents/MacOS/ClaudeX") }

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent("ClaudeXScripts-\(UUID())")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for folder in ["bin", "home", "Resources", "Sources/App", "Sources/Shared"] {
            try files.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for name in ["build.sh", "release.sh", "project.yml", "Resources/ClaudeX.icns"] {
            try files.copyItem(at: source.appendingPathComponent(name), to: root.appendingPathComponent(name))
        }
        for name in ["codesign", "pkill", "open", "xcrun", "spctl", "swift", "xcode-select"] { try stub(name, "exit 0") }
        try stub("pgrep", "exit 1")
        try stub("swiftc", #"while [ $# -gt 0 ]; do [ "$1" = "-o" ] && echo new > "$2"; shift; done; exit 0"#)
        try stub("ditto", #"for last; do :; done; echo zip > "$last""#)
    }
    override func tearDown() { try? files.removeItem(at: root) }

    private func stub(_ name: String, _ body: String) throws {
        let url = root.appendingPathComponent("bin/\(name)")
        try "#!/bin/bash\necho \"\(name) $*\" >> \"\(root.path)/calls\"\n\(body)\n"
            .write(to: url, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    private func run(_ script: String, _ arguments: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent(script).path] + arguments
        process.environment = ["PATH": root.appendingPathComponent("bin").path + ":/usr/bin:/bin", "HOME": home.path,
                               "TMPDIR": root.path, "ASC_KEY_PATH": "stub", "ASC_KEY_ID": "stub",
                               "ASC_ISSUER_ID": "stub", "CLAUDEX_SIGN_IDENTITY": "stub"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    private func installOld(widget: Bool = false) throws {
        try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "old\n".write(to: binary, atomically: true, encoding: .utf8)
        guard widget else { return }
        try files.createDirectory(at: installed.appendingPathComponent("Contents/PlugIns/ClaudeXWidget.appex"),
                                  withIntermediateDirectories: true)
    }
    private func installedVersion() -> String? { try? String(contentsOf: binary, encoding: .utf8) }
    private func applications() throws -> [String] {
        try files.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)
    }
    private func calls() -> String { (try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "" }
    private func archives() throws -> [String] {
        try files.contentsOfDirectory(atPath: root.appendingPathComponent("build").path).filter { $0.hasSuffix(".zip") }
    }

    func testInstallReplacesTheAppAndLeavesNoCopies() throws {
        XCTAssertEqual(try run("build.sh", "--install"), 0)   // nothing installed yet
        try installOld()
        XCTAssertEqual(try run("build.sh", "--install"), 0)
        XCTAssertEqual(installedVersion(), "new\n")
        XCTAssertEqual(try applications(), ["ClaudeX.app"])
    }

    func testInstallKeepsABuildWithTheWidgetUnlessToldOtherwise() throws {
        try installOld(widget: true)
        XCTAssertNotEqual(try run("build.sh", "--install"), 0)
        XCTAssertEqual(installedVersion(), "old\n")
        XCTAssertFalse(calls().contains("pkill"), "the running app must not be stopped")
        XCTAssertEqual(try run("build.sh", "--install", "--replace-widget"), 0)
        XCTAssertEqual(installedVersion(), "new\n")
    }

    func testFailedCopyLeavesTheInstalledAppAloneAndRunning() throws {
        try installOld()
        try stub("cp", #"case "$1" in -R) exit 1;; *) exec /bin/cp "$@";; esac"#)
        XCTAssertNotEqual(try run("build.sh", "--install"), 0)
        XCTAssertEqual(installedVersion(), "old\n")
        XCTAssertFalse(calls().contains("pkill"))
    }

    func testAppThatDoesNotQuitIsNotReplaced() throws {
        try installOld()
        try stub("pgrep", "exit 0")
        XCTAssertNotEqual(try run("build.sh", "--install"), 0)
        XCTAssertEqual(installedVersion(), "old\n")
        XCTAssertEqual(try applications(), ["ClaudeX.app"])
    }

    func testReleaseArchiveAppearsOnlyAfterEveryCheck() throws {
        for (tool, body) in [("xcrun", #"[ "$1" != notarytool ]"#), ("xcrun", #"[ "$1" != stapler ]"#), ("spctl", "exit 1")] {
            try stub(tool, body)
            XCTAssertNotEqual(try run("release.sh"), 0, body)
            XCTAssertEqual(try archives(), [], body)
            try stub(tool, "exit 0")
        }
        XCTAssertEqual(try run("release.sh"), 0)
        XCTAssertEqual(try archives().count, 1)
    }

    func testReleaseStopsWhenTheTestsFail() throws {
        try stub("swift", "exit 1")
        XCTAssertNotEqual(try run("release.sh"), 0)
        XCTAssertFalse(calls().contains("swiftc"))
        XCTAssertFalse(calls().contains("notarytool"))
    }
}
