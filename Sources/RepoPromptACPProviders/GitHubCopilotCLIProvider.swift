import Darwin
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess

/// Text inference through GitHub Copilot's ACP server. Each request owns a fresh process
/// and session, with no RepoPrompt MCP servers or workspace access.
package final class GitHubCopilotCLIProvider: AIProvider, Sendable {
    package static let minimumCLIVersion = "1.0.125"

    private let executableURL: URL
    private let environment: @Sendable () async -> [String: String]
    private let configurationDirectory: URL
    private let requestTimeout: Duration
    private let allowsProviderProcessLaunchForTesting: Bool
    private let activeRequests = OSAllocatedUnfairLock(initialState: [UUID: Task<Void, Never>]())

    package init(
        executableURL: URL,
        environment: @escaping @Sendable () async -> [String: String],
        configurationDirectory: URL,
        requestTimeout: Duration = .seconds(600),
        allowsProviderProcessLaunchForTesting: Bool = false
    ) {
        self.executableURL = executableURL
        self.environment = environment
        self.configurationDirectory = configurationDirectory
        self.requestTimeout = requestTimeout
        self.allowsProviderProcessLaunchForTesting = allowsProviderProcessLaunchForTesting
    }

    package func streamMessage(
        _ aiMessage: AIMessage,
        model _: AIModel,
        maxTokens _: Int?
    ) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        let prompt = try Self.promptText(from: aiMessage)
        try Task.checkCancellation()
        let requestID = UUID()
        return AsyncThrowingStream { continuation in
            let task = activeRequests.withLock { requests in
                let task = Task { [self] in
                    defer { activeRequests.withLock { $0[requestID] = nil } }
                    do {
                        let terminal = try await request(prompt: prompt, output: continuation)
                        continuation.yield(terminal)
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                requests[requestID] = task
                return task
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    package func completeMessage(
        _ aiMessage: AIMessage,
        model: AIModel,
        maxTokens: Int?
    ) async throws -> AICompletionResult {
        let stream = try await streamMessage(aiMessage, model: model, maxTokens: maxTokens)
        var text = ""
        for try await event in stream {
            switch event.type {
            case "content":
                text += event.text ?? ""
            case "message_stop":
                return AICompletionResult(text: text, promptTokens: event.promptTokens, completionTokens: event.completionTokens)
            case AIStreamResult.incompleteType:
                return AICompletionResult(
                    text: text,
                    promptTokens: event.promptTokens,
                    completionTokens: event.completionTokens,
                    completionOutcome: .incomplete(reason: event.text ?? "GitHub Copilot returned an incomplete response.")
                )
            default:
                continue
            }
        }
        try Task.checkCancellation()
        throw AIProviderError.invalidResponse(detail: "GitHub Copilot closed the stream before completing the response.")
    }

    package func dispose() async {
        let tasks = activeRequests.withLock { requests in
            let tasks = Array(requests.values)
            requests.removeAll()
            return tasks
        }
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            await task.value
        }
    }

    package static func promptText(from message: AIMessage) throws -> String {
        // Starting with a label keeps plain text such as /review from being dispatched as a CLI command.
        var sections = ["Continue the following conversation and respond with text."]
        if !message.systemPrompt.isEmpty {
            sections.append(message.systemPromptXML)
        }

        let context = try AttachmentEncoding.textOnlyBody(
            for: message.attachments,
            route: .githubCopilot,
            body: message.buildTail(embedSystemPrompt: false)
        )
        let lastUserIndex = message.conversationMessages.lastIndex { $0.role == .user }
        for (index, entry) in message.conversationMessages.enumerated() {
            let speaker = entry.role == .user ? "User" : "Assistant"
            let text = index == lastUserIndex && !context.isEmpty ? context + "\n\n" + entry.content : entry.content
            sections.append("\(speaker): \(text)")
        }
        if lastUserIndex == nil, !context.isEmpty {
            sections.append("User: \(context)")
        }
        return sections.joined(separator: "\n\n")
    }

    private func request(
        prompt: String,
        output: AsyncThrowingStream<AIStreamResult, Error>.Continuation
    ) async throws -> AIStreamResult {
        let ambientEnvironment = await environment()
        try Task.checkCancellation()
        let files = FileManager.default
        let workingDirectory = files.temporaryDirectory.appendingPathComponent("rp-copilot-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: workingDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: workingDirectory) }
        try files.createDirectory(at: configurationDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let process: SpawnedProcess
        do {
            process = try ProcessLauncher.spawn(
                command: executableURL.path,
                arguments: Self.arguments,
                environment: Self.launchEnvironment(ambientEnvironment, configurationDirectory: configurationDirectory),
                workingDirectory: workingDirectory.path,
                purpose: .provider,
                allowsProviderProcessLaunchForTesting: allowsProviderProcessLaunchForTesting,
                mergeStandardError: false
            )
        } catch {
            throw AIProviderError.invalidConfiguration(detail: "Could not start GitHub Copilot CLI. Verify that a current version of `copilot` is installed.")
        }

        let observer = ChildProcessExitObserver.observe(pid: process.pid)
        let channel = FileHandleChunkChannel(adopting: process.stdout, label: "RepoPrompt.Copilot.stdout")
        let diagnostics = FileHandleChunkChannel(adopting: process.stderr, label: "RepoPrompt.Copilot.stderr")
        // Drain diagnostics without publishing prompt fragments or retaining them in memory.
        let drain = Task.detached {
            for await _ in diagnostics.stream {
                if Task.isCancelled { break }
            }
        }
        defer {
            channel.close()
            diagnostics.close()
            drain.cancel()
        }

        let deadline = ContinuousClock.now.advanced(by: requestTimeout)
        let timeoutTask = Task.detached {
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            _ = observer.signalRootProcessFamilyIfUnreaped(processGroupID: process.processGroupID, signal: SIGKILL)
            channel.close()
        }
        let result: Result<AIStreamResult, Error> = await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                return try await Result.success(Self.exchange(
                    process: process,
                    stream: channel.stream,
                    workingDirectory: workingDirectory.path,
                    prompt: prompt,
                    output: output
                ))
            } catch {
                if Task.isCancelled { return .failure(CancellationError()) }
                if ContinuousClock.now >= deadline {
                    return .failure(AIProviderError.invalidResponse(detail: "GitHub Copilot timed out before completing the response."))
                }
                return .failure(error)
            }
        } onCancel: {
            // Interrupt an in-flight write as well as a task waiting for stdout.
            _ = observer.signalRootProcessFamilyIfUnreaped(processGroupID: process.processGroupID, signal: SIGKILL)
            channel.close()
        }
        timeoutTask.cancel()
        process.stdin?.closeFile()
        await ProcessTermination.terminateObservedProcessFamily(observer: observer, processGroupID: process.processGroupID)
        try Task.checkCancellation()
        return try result.get()
    }

    private static let arguments = [
        // The CLI ignores an empty available-tools value. Excluding the sole
        // allowlisted tool uses the documented composition of the two filters.
        "--acp", "--stdio", "--available-tools=view", "--excluded-tools=view",
        "--disable-builtin-mcps", "--disable-mcp-server=computer-use", "--no-custom-instructions", "--no-ask-user",
        "--log-level=none",
        "--no-auto-update", "--no-experimental", "--disallow-temp-dir", "--sync-session=off"
    ]

    package static func launchEnvironment(
        _ environment: [String: String],
        configurationDirectory: URL
    ) -> [String: String] {
        var result = environment.filter { key, _ in inheritsEnvironmentKey(key) }
        result["COPILOT_HOME"] = configurationDirectory.path
        let cacheDirectory = configurationDirectory.appendingPathComponent("Cache", isDirectory: true)
        result["COPILOT_CACHE_HOME"] = cacheDirectory.path
        result["COPILOT_PKG_CACHE_HOME"] = cacheDirectory.appendingPathComponent("Packages", isDirectory: true).path
        // A terminal's gh login must not take over billing for this profile.
        result["GH_CONFIG_DIR"] = configurationDirectory.appendingPathComponent("GitHub CLI", isDirectory: true).path
        return ProcessEnvironmentSanitizer.sanitizedForChildLaunch(result)
    }

    private static func inheritsEnvironmentKey(_ key: String) -> Bool {
        switch key {
        case "COPILOT_GH_HOST", "COPILOT_MODEL":
            true
        case "GITHUB_TOKEN", "GH_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ASKPASS":
            false
        default:
            !key.hasPrefix("COPILOT_") && !key.hasPrefix("GITHUB_COPILOT_")
        }
    }

    private static func exchange(
        process: SpawnedProcess,
        stream: AsyncStream<Data>,
        workingDirectory: String,
        prompt: String,
        output: AsyncThrowingStream<AIStreamResult, Error>.Continuation
    ) async throws -> AIStreamResult {
        guard let descriptor = process.stdinDescriptor else { throw protocolFailure }
        try send(method: "initialize", id: 1, params: [
            "protocolVersion": 1,
            "clientInfo": ["name": "RepoPrompt", "version": "1"],
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false]
        ], to: descriptor)

        var framer = LineFramer(limits: .init(maxLineBytes: 8 * 1024 * 1024, maxCarryBytes: 8 * 1024 * 1024, tailRetainBytes: 0))
        var expectedResponse = 1
        var sessionID: String?
        var hasText = false
        for await chunk in stream {
            try Task.checkCancellation()
            var lines: [Data] = []
            guard framer.feed(chunk, onLine: { lines.append($0) }) == nil else { throw protocolFailure }
            for line in lines {
                guard let line = trimmedASCIIWhitespace(line) else { continue }
                guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      frame["jsonrpc"] as? String == "2.0" else { throw protocolFailure }
                if let method = frame["method"] as? String {
                    if let id = frame["id"] {
                        // ACP server requests cannot acquire filesystem, terminal, or tool permissions.
                        if method == "session/request_permission" {
                            try write(["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "cancelled"]]], to: descriptor)
                        } else {
                            try write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not supported"]], to: descriptor)
                        }
                    } else if method == "session/update", let sessionID,
                              let params = frame["params"] as? [String: Any], params["sessionId"] as? String == sessionID,
                              let update = params["update"] as? [String: Any],
                              update["sessionUpdate"] as? String == "agent_message_chunk",
                              let content = update["content"] as? [String: Any], content["type"] as? String == "text",
                              let text = content["text"] as? String, !text.isEmpty
                    {
                        hasText = true
                        output.yield(AIStreamResult(type: "content", text: text))
                    }
                    continue
                }
                guard frame["id"] as? Int == expectedResponse else { continue }
                if let error = frame["error"] as? [String: Any] {
                    throw responseFailure(error)
                }
                guard let response = frame["result"] as? [String: Any] else { throw protocolFailure }
                switch expectedResponse {
                case 1:
                    guard response["protocolVersion"] as? Int == 1 else { throw protocolFailure }
                    let agent = response["agentInfo"] as? [String: Any]
                    guard let version = agent?["version"] as? String,
                          isSupportedVersion(version)
                    else {
                        throw AIProviderError.invalidConfiguration(
                            detail: "RepoPrompt requires GitHub Copilot CLI \(minimumCLIVersion) or later. Update Copilot CLI and try again."
                        )
                    }
                    try send(method: "session/new", id: 2, params: ["cwd": workingDirectory, "mcpServers": []], to: descriptor)
                case 2:
                    guard let id = response["sessionId"] as? String, !id.isEmpty else { throw protocolFailure }
                    sessionID = id
                    try send(method: "session/prompt", id: 3, params: [
                        "sessionId": id,
                        "prompt": [["type": "text", "text": prompt]]
                    ], to: descriptor)
                default:
                    return try terminalResult(response, hasText: hasText)
                }
                expectedResponse += 1
            }
        }
        try Task.checkCancellation()
        throw AIProviderError.invalidResponse(detail: "GitHub Copilot CLI closed before completing the request. Verify that you have a current Copilot CLI and are signed in.")
    }

    private static func terminalResult(_ response: [String: Any], hasText: Bool) throws -> AIStreamResult {
        guard let reason = response["stopReason"] as? String else { throw protocolFailure }
        let usage = response["usage"] as? [String: Any]
        let promptTokens = usage?["inputTokens"] as? Int
        let completionTokens = usage?["outputTokens"] as? Int
        let incompleteReason: String
        switch reason {
        case "end_turn":
            guard hasText else { throw AIProviderError.invalidResponse(detail: "GitHub Copilot returned no response text.") }
            return AIStreamResult(type: "message_stop", text: nil, promptTokens: promptTokens, completionTokens: completionTokens, stopReason: reason)
        case "max_tokens":
            incompleteReason = "GitHub Copilot reached the output token limit."
        case "max_turn_requests":
            incompleteReason = "GitHub Copilot reached the turn request limit."
        case "refusal":
            incompleteReason = "GitHub Copilot declined to continue the response."
        case "cancelled":
            throw CancellationError()
        default:
            throw protocolFailure
        }
        return AIStreamResult(
            type: AIStreamResult.incompleteType, text: incompleteReason,
            promptTokens: promptTokens, completionTokens: completionTokens, stopReason: reason
        )
    }

    private static func send(method: String, id: Int, params: [String: Any], to descriptor: Int32) throws {
        try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params], to: descriptor)
    }

    private static func write(_ value: [String: Any], to descriptor: Int32) throws {
        do {
            var data = try JSONSerialization.data(withJSONObject: value)
            data.append(0x0A)
            try FDWriteSupport.writeAll(data, to: descriptor)
        } catch {
            throw protocolFailure
        }
    }

    private static func responseFailure(_ error: [String: Any]) -> AIProviderError {
        let code = error["code"] as? Int
        let message = (error["message"] as? String ?? "").lowercased()
        if ["authentication required", "no authentication information", "not logged in", "not authenticated"]
            .contains(where: message.contains)
        {
            return .invalidConfiguration(detail: "GitHub Copilot sign-in is required. Follow the sign-in instructions in RepoPrompt’s GitHub Copilot settings.")
        }
        return .invalidResponse(detail: "GitHub Copilot could not complete the request (ACP error \(code.map(String.init) ?? "unknown")).")
    }

    private static func isSupportedVersion(_ version: String) -> Bool {
        let release = version.split(whereSeparator: { $0 == "-" || $0 == "+" }).first
        let components = release?.split(separator: ".", omittingEmptySubsequences: false) ?? []
        let parts = components.compactMap { Int($0) }
        let minimum = minimumCLIVersion.split(separator: ".").compactMap { Int($0) }
        return components.count == 3 && parts.count == 3 && !parts.lexicographicallyPrecedes(minimum)
    }

    private static var protocolFailure: AIProviderError {
        .invalidResponse(detail: "GitHub Copilot CLI returned an invalid ACP response. Verify that you have a current Copilot CLI.")
    }
}
