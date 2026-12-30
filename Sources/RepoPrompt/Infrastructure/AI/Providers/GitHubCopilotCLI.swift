import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptProcess
import RepoPromptSettingsCore
import RepoPromptShared

enum GitHubCopilotCLI {
    @MainActor private static var isSigningIn = false

    static var configurationDirectory: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            .appendingPathComponent("GitHub Copilot", isDirectory: true)
    }

    @MainActor
    static func beginSignIn() async throws {
        guard !isSigningIn else {
            throw AIProviderError.invalidConfiguration(detail: "GitHub sign-in is already in progress in another Settings window.")
        }
        isSigningIn = true
        defer { isSigningIn = false }

        let executableURL = try await GitHubCopilotRuntimeManager().install()
        try Task.checkCancellation()
        let runner = try await makeRunner(executableURL: executableURL)
        let result = try await runner.run(
            args: ["--no-auto-update", "--log-level=none", "login", "--web-flow"],
            stdin: nil,
            outputMode: .none,
            timeout: 600,
            cancelChildOnTaskCancellation: true
        )
        try Task.checkCancellation()
        guard !result.timedOut, result.status == 0, await isSignedIn() else {
            throw AIProviderError.invalidConfiguration(detail: "GitHub sign-in did not complete. Try connecting again in Settings.")
        }
    }

    static func isSignedIn() async -> Bool {
        guard let executableURL = GitHubCopilotRuntimeManager.installedExecutableURL() else { return false }
        do {
            let runner = try await makeRunner(executableURL: executableURL)
            let result = try await runner.run(
                args: ["--headless", "--stdio", "--no-auto-update", "--log-level=none"],
                stdin: authStatusRequest,
                outputMode: .none,
                timeout: 10,
                cancelChildOnTaskCancellation: true
            )
            return !result.timedOut && result.status == 0 && isAuthenticatedResponse(result.stdout)
        } catch {
            return false
        }
    }

    static func filteredEnvironment() async -> [String: String] {
        let environment = await ProcessEnvironmentBuilder.build(.init(purpose: .cliRunner)).environment
        let removedNames = await MainActor.run {
            GlobalSettingsStore.shared.providerEnvironmentRemovedNames(for: "githubCopilot")
        }
        return ProviderEnvironmentFiltering.applying(removedNames: removedNames, to: environment)
    }

    private static func makeRunner(executableURL: URL) async throws -> CLIProcessRunner {
        let profileDirectory = configurationDirectory
        try FileManager.default.createDirectory(
            at: profileDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let ambientEnvironment = await filteredEnvironment()
        let environment = GitHubCopilotCLIProvider.launchEnvironment(
            ambientEnvironment,
            configurationDirectory: profileDirectory
        )
        return CLIProcessRunner(config: CLIProcessConfiguration(
            command: executableURL.path,
            environment: environment,
            environmentFilter: { _, _ in environment },
            additionalPaths: [],
            shellLookupMode: .disabled
        ))
    }

    private static var authStatusRequest: String {
        let payload = #"{"jsonrpc":"2.0","id":1,"method":"auth.getStatus","params":{}}"#
        return "Content-Length: \(payload.utf8.count)\r\n\r\n\(payload)"
    }

    private static func isAuthenticatedResponse(_ output: Data) -> Bool {
        guard let separator = output.range(of: Data("\r\n\r\n".utf8)),
              let response = try? JSONDecoder().decode(AuthStatusResponse.self, from: output.suffix(from: separator.upperBound))
        else { return false }
        return response.id == 1 && response.result.isAuthenticated
    }

    private struct AuthStatusResponse: Decodable {
        struct Status: Decodable {
            let isAuthenticated: Bool
        }

        let id: Int
        let result: Status
    }
}
