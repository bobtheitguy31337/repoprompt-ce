import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class GitHubCopilotCLIProviderTests: XCTestCase {
    func testRunsTextOnlyACPRequestAndAggregatesStreamedText() async throws {
        let fixture = try Fixture(mode: "complete")
        defer { fixture.remove() }
        // Larger than an argv element on macOS, with content that resembles a CLI command and a file reference.
        let prompt = "/review @/private/example\n" + String(repeating: "sample line\n", count: 30000)
        let result = try await fixture.provider.completeMessage(
            AIMessage(systemPrompt: "Answer from supplied context.", userMessage: prompt),
            model: .githubCopilotDefault,
            maxTokens: nil
        )
        XCTAssertEqual(result.text, "First part, second part.")
        XCTAssertEqual(result.promptTokens, 12)
        XCTAssertEqual(result.completionTokens, 7)
        XCTAssertEqual(result.completionOutcome, .completed)
    }

    func testReportsTerminalLimitAndPreservesPartialText() async throws {
        let fixture = try Fixture(mode: "limit")
        defer { fixture.remove() }
        let result = try await fixture.complete()
        XCTAssertEqual(result.text, "First part, ")
        XCTAssertEqual(result.completionOutcome, .incomplete(reason: "GitHub Copilot reached the output token limit."))
    }

    func testUnexpectedEOFDoesNotCompletePartialResponse() async throws {
        let fixture = try Fixture(mode: "eof")
        defer { fixture.remove() }
        let stream = try await fixture.stream()
        var events: [String] = []
        do {
            for try await event in stream {
                events.append(event.type)
            }
            XCTFail("Expected a transport error for EOF before a terminal response")
        } catch {
            XCTAssertEqual(events, ["content"])
            XCTAssertTrue(error.localizedDescription.contains("closed before completing"))
        }
    }

    func testRejectsOldCLIBeforeOpeningSession() async throws {
        let fixture = try Fixture(mode: "old")
        defer { fixture.remove() }
        do {
            _ = try await fixture.complete()
            XCTFail("Expected unsupported CLI version to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(GitHubCopilotCLIProvider.minimumCLIVersion))
        }
    }

    func testAuthenticationRequiredReceivesSignInGuidance() async throws {
        let fixture = try Fixture(mode: "auth")
        defer { fixture.remove() }
        do {
            _ = try await fixture.complete()
            XCTFail("Expected sign-in requirement")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("sign-in is required"))
        }
    }

    func testDisposalCancelsAnInFlightPrompt() async throws {
        let fixture = try Fixture(mode: "wait")
        defer { fixture.remove() }
        let stream = try await fixture.stream()
        var iterator = stream.makeAsyncIterator()
        let chunk = try await iterator.next()
        XCTAssertEqual(chunk?.type, "content")
        await fixture.provider.dispose()
        do {
            let terminal = try await iterator.next()
            XCTFail("Expected cancellation, received \(terminal?.type ?? "end of stream")")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}

private struct Fixture {
    let directory: URL
    let provider: GitHubCopilotCLIProvider

    init(mode: String) throws {
        let files = FileManager.default
        directory = files.temporaryDirectory.appendingPathComponent("rp-copilot-fixture-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let executableURL = directory.appendingPathComponent("copilot")
        try Self.script.write(to: executableURL, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executableURL.path)
        provider = GitHubCopilotCLIProvider(
            executableURL: executableURL,
            environment: {
                [
                    "PATH": "/usr/bin:/bin",
                    "FIXTURE_MODE": mode,
                    "COPILOT_ALLOW_ALL": "true",
                    "COPILOT_PROVIDER_BASE_URL": "https://invalid.test",
                    "COPILOT_GITHUB_TOKEN": "ambient-fixture-token",
                    "GH_CONFIG_DIR": "/ambient/gh"
                ]
            },
            configurationDirectory: directory.appendingPathComponent("profile"),
            requestTimeout: .seconds(15),
            allowsProviderProcessLaunchForTesting: true
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func complete() async throws -> AICompletionResult {
        try await provider.completeMessage(
            AIMessage(systemPrompt: "", userMessage: "Hello"), model: .githubCopilotDefault, maxTokens: nil
        )
    }

    func stream() async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        try await provider.streamMessage(
            AIMessage(systemPrompt: "", userMessage: "Hello"), model: .githubCopilotDefault, maxTokens: nil
        )
    }

    static let script = #"""
    #!/usr/bin/python3
    import json
    import os
    import sys
    import time

    def read():
        return json.loads(sys.stdin.readline())

    def emit(**fields):
        print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)

    def reply(request, **result):
        emit(id=request["id"], result=result)

    def chunk(session, text):
        emit(method="session/update", params={"sessionId": session, "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}
        }})

    flags = set(sys.argv[1:])
    assert {
        "--acp", "--stdio", "--available-tools=view", "--excluded-tools=view", "--sync-session=off",
        "--disable-builtin-mcps", "--disable-mcp-server=computer-use", "--log-level=none"
    } <= flags
    assert "COPILOT_ALLOW_ALL" not in os.environ
    assert "COPILOT_PROVIDER_BASE_URL" not in os.environ
    assert "COPILOT_GITHUB_TOKEN" not in os.environ
    assert os.path.samefile(os.environ["COPILOT_HOME"], os.path.join(os.path.dirname(__file__), "profile"))
    assert os.environ["GH_CONFIG_DIR"] == os.path.join(os.environ["COPILOT_HOME"], "GitHub CLI")
    assert os.environ["COPILOT_CACHE_HOME"] == os.path.join(os.environ["COPILOT_HOME"], "Cache")
    assert os.environ["COPILOT_PKG_CACHE_HOME"] == os.path.join(os.environ["COPILOT_CACHE_HOME"], "Packages")

    mode = os.environ["FIXTURE_MODE"]
    initialize = read()
    assert initialize["method"] == "initialize"
    assert initialize["params"]["clientCapabilities"]["terminal"] is False
    assert initialize["params"]["clientCapabilities"]["fs"] == {"readTextFile": False, "writeTextFile": False}
    version = "1.0.34" if mode == "old" else "1.0.125"
    reply(initialize, protocolVersion=1, agentInfo={"version": version})
    if mode == "old":
        assert not sys.stdin.readline()
        sys.exit(0)

    new = read()
    assert new["method"] == "session/new"
    assert os.path.samefile(new["params"]["cwd"], os.getcwd())
    assert new["params"]["mcpServers"] == []
    if mode == "auth":
        emit(id=new["id"], error={"code": -32000, "message": "Authentication required"})
        sys.exit(0)

    reply(new, sessionId="copilot-test")
    prompt = read()
    assert prompt["method"] == "session/prompt"
    assert prompt["params"]["sessionId"] == "copilot-test"
    blocks = prompt["params"]["prompt"]
    assert len(blocks) == 1 and blocks[0]["type"] == "text"
    assert blocks[0]["text"].startswith("Continue the following conversation")
    if mode == "complete":
        assert "<system_prompt>\nAnswer from supplied context.\n</system_prompt>" in blocks[0]["text"]
        assert "User: /review @/private/example\n" in blocks[0]["text"]
        assert len(blocks[0]["text"]) > 300_000
        emit(id="permission", method="session/request_permission", params={"sessionId": "copilot-test"})
        assert read()["result"]["outcome"]["outcome"] == "cancelled"
        chunk("another-session", "ignored")
    chunk("copilot-test", "First part, ")
    if mode == "complete":
        chunk("copilot-test", "second part.")
        reply(prompt, stopReason="end_turn", usage={"inputTokens": 12, "outputTokens": 7})
    elif mode == "limit":
        reply(prompt, stopReason="max_tokens")
    elif mode == "wait":
        time.sleep(120)
    """#
}
