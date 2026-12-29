import XCTest
@testable import JotCore

/// Runs the real swap script on stand-in apps, with `open`, `codesign` and `mv` replaced so each step can fail.
final class UpdateSwapTests: XCTestCase {
    private struct Outcome {
        let installed: String?, kept: String?, opened: String, stagingExists: Bool
    }

    func testAGoodUpdateReplacesTheAppAndCleansUp() throws {
        let outcome = try swap()
        XCTAssertEqual(outcome.installed, "new")
        XCTAssertEqual(outcome.opened, "Applications/Jot.app")
        XCTAssertFalse(outcome.stagingExists)
    }

    func testARejectedUpdateRestoresThePreviousApp() throws {
        let outcome = try swap(signatureValid: false)
        XCTAssertEqual(outcome.installed, "old")
        XCTAssertEqual(outcome.opened, "Applications/Jot.app")
        XCTAssertFalse(outcome.stagingExists)
    }

    func testAnUpdateThatCannotMoveInRestoresThePreviousApp() throws {
        let outcome = try swap(failingMoves: ["*/staging/Jot.app to *"])
        XCTAssertEqual(outcome.installed, "old")
        XCTAssertFalse(outcome.stagingExists)
    }

    func testThePreviousAppSurvivesWhenItCannotBeRestored() throws {
        let outcome = try swap(failingMoves: ["*/staging/Jot.app to *", "*/Jot-previous.app to *"])
        XCTAssertNil(outcome.installed)
        XCTAssertEqual(outcome.kept, "old")
        XCTAssertEqual(outcome.opened, "staging/Jot-previous.app")
    }

    func testThePreviousAppSurvivesWhenTheRejectedOneIsStuck() throws {
        let outcome = try swap(signatureValid: false, failingMoves: ["* to *.rejected"])
        XCTAssertEqual(outcome.kept, "old")
        XCTAssertEqual(outcome.opened, "staging/Jot-previous.app")
    }

    /// `failingMoves` are shell patterns for "source to destination"; a move that matches one fails.
    private func swap(signatureValid: Bool = true, failingMoves: [String] = []) throws -> Outcome {
        let root = FileManager.default.temporaryDirectory.appending(path: "jot-swap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appending(path: "staging"), target = root.appending(path: "Applications/Jot.app")
        let new = staging.appending(path: "Jot.app"), previous = staging.appending(path: "Jot-previous.app")
        let tools = root.appending(path: "tools"), opened = root.appending(path: "opened")
        for (app, name) in [(new, "new"), (target, "old")] {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try name.write(to: app.appending(path: "name"), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let blocked = failingMoves.map { "case \"$1 to $2\" in \($0.replacingOccurrences(of: " ", with: "\\ "))) exit 1;; esac" }
        for (tool, body) in [
            "open": "printf %s \"${1#\(root.path)/}\" >> '\(opened.path)'",
            "codesign": "exit \(signatureValid ? 0 : 1)",
            "mv": (blocked + ["exec /bin/mv \"$@\""]).joined(separator: "\n"),
        ] {
            let url = tools.appending(path: tool)
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let script = staging.appending(path: "swap.sh")
        try UpdateSwap.script.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // No process has this pid: macOS stops at 99998.
        process.arguments = [script.path, "999999", new.path, previous.path, root.appending(path: "log").path, target.path]
        process.environment = ["PATH": "\(tools.path):/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        func name(_ app: URL) -> String? { try? String(contentsOf: app.appending(path: "name"), encoding: .utf8) }
        return Outcome(installed: name(target), kept: name(previous), opened: (try? String(contentsOf: opened, encoding: .utf8)) ?? "",
                       stagingExists: FileManager.default.fileExists(atPath: staging.path))
    }
}
