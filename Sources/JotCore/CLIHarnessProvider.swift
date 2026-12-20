import Foundation

/// Auto-detects installed CLI harness binaries (`claude`, `codex`, `pi`) on this Mac.
/// Bundled macOS apps inherit a minimal PATH, so common Homebrew and user bin directories are checked explicitly.
public enum CLIHarnessLocator {
    public static func locate(_ kind: ProviderKind,
                              environment: [String: String] = ProcessInfo.processInfo.environment,
                              isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        guard let binary = kind.cliBinaryName else { return nil }
        for directory in searchDirectories(environment: environment) {
            let candidate = (directory as NSString).appendingPathComponent(binary)
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    public static func searchDirectories(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        let home = environment["HOME"] ?? NSHomeDirectory()
        var candidates: [String] = []
        if let path = environment["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map(String.init))
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.bun/bin",
            "\(home)/.npm-global/bin",
            "/usr/bin",
        ])
        var seen = Set<String>()
        return candidates.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func mergedPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        searchDirectories(environment: environment).joined(separator: ":")
    }
}

/// Runs a locally installed CLI agent harness (`claude -p`, `codex exec`, `pi -p`) as a stateless single-shot
/// text generator. Spawns a fresh process per request (~1.5–4 s startup overhead); gated off live cleanup/typo-fix.
public struct CLIHarnessProvider: GenerationProvider {
    public struct Invocation: Sendable, Equatable {
        public let executablePath: String
        public let arguments: [String]
        public let stdin: String
        public let outputFile: URL?
        public let timeout: TimeInterval
    }

    public struct ExecutionResult: Sendable, Equatable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
        public let outputFileText: String?

        public init(exitCode: Int32, stdout: String, stderr: String = "", outputFileText: String? = nil) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
            self.outputFileText = outputFileText
        }
    }

    public enum Failure: Error, Equatable {
        case exitStatus(Int32)
        case emptyOutput
        case timedOut
    }

    public typealias Runner = @Sendable (Invocation) async throws -> ExecutionResult

    public let kind: ProviderKind
    public let model: String
    public let binaryPath: String?
    public let timeout: TimeInterval
    private let run: Runner

    public init(kind: ProviderKind,
                model: String = "",
                binaryPath: String? = nil,
                timeout: TimeInterval = 60,
                runner: Runner? = nil) {
        self.kind = kind
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.binaryPath = binaryPath
        self.timeout = timeout
        self.run = runner ?? Self.runProcess
    }

    public var isOnDevice: Bool { false }

    public var availability: CleanupAvailability {
        guard kind.isCLIHarness, let binaryPath, !binaryPath.isEmpty else { return .notConfigured }
        return .available
    }

    public func generate(_ request: ModelRequest) async throws -> String {
        guard kind.isCLIHarness, let binaryPath, !binaryPath.isEmpty else {
            throw ModelUnavailable(reason: CleanupAvailability.notConfigured.rawValue)
        }
        let invocation = Self.buildInvocation(kind: kind, binaryPath: binaryPath, model: model, request: request, timeout: timeout)
        defer {
            if let file = invocation.outputFile { try? FileManager.default.removeItem(at: file) }
        }
        let result = try await run(invocation)
        guard result.exitCode == 0 else { throw Failure.exitStatus(result.exitCode) }
        let raw = (result.outputFileText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? result.outputFileText!
            : result.stdout
        let cleaned = RemoteModelProvider.withoutReasoning(raw)
        guard !cleaned.isEmpty else { throw Failure.emptyOutput }
        return cleaned
    }

    public func generateTexts(_ request: ModelRequest) async throws -> [String] {
        let asking = ModelRequest(instructions: request.instructions + " " + RemoteModelProvider.listInstruction,
                                  prompt: request.prompt,
                                  maximumResponseTokens: request.maximumResponseTokens)
        return try RemoteModelProvider.texts(from: try await generate(asking))
    }

    public static func buildInvocation(kind: ProviderKind,
                                       binaryPath: String,
                                       model: String,
                                       request: ModelRequest,
                                       timeout: TimeInterval) -> Invocation {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .claudeCLI:
            var args = ["-p", "--output-format", "text", "--no-session-persistence", "--tools", ""]
            if !request.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                args.append(contentsOf: ["--system-prompt", request.instructions])
            }
            if !trimmedModel.isEmpty {
                args.append(contentsOf: ["--model", trimmedModel])
            }
            return Invocation(executablePath: binaryPath, arguments: args, stdin: request.prompt, outputFile: nil, timeout: timeout)

        case .codexCLI:
            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("jot-codex-\(UUID().uuidString).txt")
            var args = ["exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral",
                        "--color", "never", "--output-last-message", outputURL.path]
            if !trimmedModel.isEmpty {
                args.append(contentsOf: ["-m", trimmedModel])
            }
            args.append("-")
            let combined: String
            if request.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                combined = request.prompt
            } else {
                combined = "\(request.instructions)\n\n\(request.prompt)"
            }
            return Invocation(executablePath: binaryPath, arguments: args, stdin: combined, outputFile: outputURL, timeout: timeout)

        case .piCLI:
            var args = ["-p", "--no-session", "--no-tools"]
            if !request.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                args.append(contentsOf: ["--system-prompt", request.instructions])
            }
            if !trimmedModel.isEmpty {
                args.append(contentsOf: ["--model", trimmedModel])
            }
            return Invocation(executablePath: binaryPath, arguments: args, stdin: request.prompt, outputFile: nil, timeout: timeout)

        default:
            return Invocation(executablePath: binaryPath, arguments: [], stdin: request.prompt, outputFile: nil, timeout: timeout)
        }
    }

    private static func runProcess(_ invocation: Invocation) async throws -> ExecutionResult {
        try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "space.jot.cli-harness")
            queue.async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: invocation.executablePath)
                process.arguments = invocation.arguments
                process.currentDirectoryURL = FileManager.default.temporaryDirectory
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = CLIHarnessLocator.mergedPath(environment: env)
                process.environment = env

                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let lock = NSLock()
                var timedOut = false
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(1, invocation.timeout))
                timer.setEventHandler {
                    lock.withLock { timedOut = true }
                    if process.isRunning { process.terminate() }
                }

                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    continuation.resume(throwing: error)
                    return
                }
                timer.resume()

                if let data = invocation.stdin.data(using: .utf8) {
                    stdinPipe.fileHandleForWriting.write(data)
                }
                try? stdinPipe.fileHandleForWriting.close()

                // Read stdout and stderr concurrently to avoid pipe-buffer deadlocks on large outputs.
                let readGroup = DispatchGroup()
                final class Box: @unchecked Sendable { var data = Data() }
                let stdoutBox = Box()
                let stderrBox = Box()
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }

                process.waitUntilExit()
                timer.cancel()
                readGroup.wait()

                if lock.withLock({ timedOut }) {
                    continuation.resume(throwing: Failure.timedOut)
                    return
                }

                let stdout = String(data: stdoutBox.data, encoding: .utf8) ?? ""
                let stderr = String(data: stderrBox.data, encoding: .utf8) ?? ""
                let fileText = invocation.outputFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                continuation.resume(returning: ExecutionResult(exitCode: process.terminationStatus,
                                                               stdout: stdout,
                                                               stderr: stderr,
                                                               outputFileText: fileText))
            }
        }
    }
}
