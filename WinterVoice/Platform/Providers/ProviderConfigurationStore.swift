import os
import Combine
import Foundation

protocol CredentialStoring: AnyObject {
    func read() throws -> String?
    func write(_ value: String) throws
    func delete() throws
}

/// Stores the remote API key in an owner-only file under Application Support.
/// Deliberately not the Keychain: Keychain access is bound to the code
/// signature, so every ad-hoc or development rebuild is a different Keychain
/// client and each launch interrupts with a login-password prompt.
final class FileCredentialStore: CredentialStoring {
    private let url: URL
    private let fileManager = FileManager.default

    init(root: URL? = nil, fileName: String = "remote-api-key") {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
        let directory = root
            ?? applicationSupport.appendingPathComponent("WinterVoice", isDirectory: true)
        url = directory.appendingPathComponent(fileName)
    }

    func read() throws -> String? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let value = String(data: data, encoding: .utf8) else {
            throw DictationFailure(
                message: "Could not read the API key.",
                recovery: "Re-enter the API key in Transcription settings."
            )
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func write(_ value: String) throws {
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(value.utf8).write(to: url, options: .atomic)
            try fileManager.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
        } catch {
            throw DictationFailure(
                message: "Could not save the API key.",
                recovery: "Check disk access and try again."
            )
        }
    }

    func delete() throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw DictationFailure(
                message: "Could not remove the API key.",
                recovery: "Remove the \(url.lastPathComponent) file in Application Support/WinterVoice."
            )
        }
    }
}

@MainActor
final class ProviderConfigurationStore: ObservableObject {
    @Published var remote: RemoteProviderConfiguration
    /// The OpenAI-compatible provider's API key is saved.
    @Published private(set) var hasAPIKey: Bool
    /// A ChatGPT (Codex) OAuth sign-in is saved, so the token refreshes itself.
    @Published private(set) var hasChatGPTLogin: Bool

    /// The ISO 639-1 code sent as the transcription `language`; `nil` means
    /// auto-detect.
    @Published var languageCode: String? {
        didSet { defaults.set(languageCode ?? Self.autoLanguage, forKey: Keys.language) }
    }

    private static let autoLanguage = "auto"

    private enum Keys {
        static let remote = "transcription.remote.configuration"
        static let language = "transcription.language"
    }
    private let defaults: UserDefaults
    /// The OpenAI-compatible API key; ChatGPT uses only the sign-in below.
    private let credentials: CredentialStoring
    private let loginCredentials: CredentialStoring
    private let oauthClient: CodexOAuthClient
    private let now: () -> Date
    private var chatGPTLoginRefresh: Task<CodexOAuthSession, Error>?
    private static let log = Logger(subsystem: "WinterVoice", category: "ChatGPTSignIn")

    /// A token with less than this left is refreshed before use, so a
    /// dictation never starts on a token about to lapse.
    static let chatGPTRefreshMargin: TimeInterval = 24 * 60 * 60

    init(
        defaults: UserDefaults = .standard,
        credentials: CredentialStoring = FileCredentialStore(),
        loginCredentials: CredentialStoring = FileCredentialStore(fileName: "chatgpt-codex-oauth"),
        oauthClient: CodexOAuthClient = .init(),
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.credentials = credentials
        self.loginCredentials = loginCredentials
        self.oauthClient = oauthClient
        self.now = now
        hasChatGPTLogin = ((try? loginCredentials.read()) ?? nil).flatMap(Self.decodeLogin) != nil
        let remoteData = defaults.data(forKey: Keys.remote)
        remote = remoteData.flatMap { try? JSONDecoder().decode(RemoteProviderConfiguration.self, from: $0) } ?? .init()
        hasAPIKey = ((try? credentials.read()) ?? nil)?.isEmpty == false
        if let stored = defaults.string(forKey: Keys.language) {
            languageCode = stored == Self.autoLanguage ? nil : stored
        } else {
            // One-time adoption of the retired free-text remote "language"
            // field, kept only when it was already a known ISO code.
            let legacy = remoteData
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .flatMap { $0["language"] as? String }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            languageCode = legacy.flatMap { TranscriptionLanguage.isKnown($0) ? $0 : nil }
        }
    }

    func saveRemote(_ configuration: RemoteProviderConfiguration, apiKey: String?) throws {
        remote = configuration
        defaults.set(try JSONEncoder().encode(configuration), forKey: Keys.remote)
        if let apiKey, !apiKey.isEmpty { try credentials.write(apiKey) }
        hasAPIKey = (try credentials.read())?.isEmpty == false
    }

    func apiKey() throws -> String? { try credentials.read() }

    func removeAPIKey() throws {
        try credentials.delete()
        hasAPIKey = false
    }

    // MARK: ChatGPT (Codex) OAuth sign-in

    func saveChatGPTLogin(_ session: CodexOAuthSession) throws {
        try loginCredentials.write(Self.encodeLogin(session))
        hasChatGPTLogin = true
    }

    func removeChatGPTLogin() throws {
        try loginCredentials.delete()
        hasChatGPTLogin = false
    }

    func chatGPTLogin() -> CodexOAuthSession? {
        ((try? loginCredentials.read()) ?? nil).flatMap(Self.decodeLogin)
    }

    private static func encodeLogin(_ session: CodexOAuthSession) -> String {
        (try? JSONEncoder().encode(session)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    private static func decodeLogin(_ raw: String) -> CodexOAuthSession? {
        guard let data = raw.data(using: .utf8),
              let session = try? JSONDecoder().decode(CodexOAuthSession.self, from: data),
              !session.accessToken.isEmpty, !session.refreshToken.isEmpty else { return nil }
        return session
    }

    /// An access token from the saved sign-in, refreshed via its refresh
    /// token when it is close to expiry or ChatGPT just `rejected` it.
    /// Concurrent callers share one refresh; a failed refresh still falls
    /// back to the saved token while it is valid and was not rejected.
    func chatGPTAccessToken(rejected: String? = nil) async throws -> String {
        guard let session = chatGPTLogin() else { throw Self.signInRequired }
        let saved = ChatGPTAccessToken(session.accessToken)
        let usable = saved.flatMap { $0.value != rejected && !$0.isExpired(at: now()) ? $0 : nil }
        if let usable, usable.expiresAt.map({ $0.timeIntervalSince(now()) > Self.chatGPTRefreshMargin }) ?? true {
            return usable.value
        }
        do {
            return try await refreshChatGPTLogin(session).accessToken
        } catch let failure as DictationFailure {
            if let usable { return usable.value }
            throw failure
        }
    }

    static let signInRequired = DictationFailure(
        message: "Sign in with ChatGPT first.",
        recovery: "Open MacVoice Settings → Transcription and choose Sign in with ChatGPT."
    )

    private func refreshChatGPTLogin(_ session: CodexOAuthSession) async throws -> CodexOAuthSession {
        if let chatGPTLoginRefresh { return try await chatGPTLoginRefresh.value }
        let client = oauthClient
        let task = Task { [weak self] () throws -> CodexOAuthSession in
            defer { self?.chatGPTLoginRefresh = nil }
            do {
                let refreshed = try await client.refresh(session)
                // The refresh token rotates: losing this write means the next
                // refresh presents a spent token and the sign-in is lost.
                do { try self?.loginCredentials.write(Self.encodeLogin(refreshed)) } catch {
                    Self.log.error("Could not save the refreshed ChatGPT sign-in: \(String(describing: error), privacy: .public)")
                }
                self?.hasChatGPTLogin = true
                return refreshed
            } catch let failure as DictationFailure where failure == CodexOAuthClient.sessionExpiredFailure {
                try? self?.removeChatGPTLogin()
                throw failure
            }
        }
        chatGPTLoginRefresh = task
        return try await task.value
    }

    func readiness() -> ProviderReadiness {
        if remote.kind == .chatGPTWeb { return chatGPTReadiness() }
        do {
            _ = try RemoteTranscriptionProvider.endpoint(for: remote)
            return .ready(hasAPIKey
                ? "Generic OpenAI-compatible remote provider is configured with a saved API key."
                : "Generic OpenAI-compatible remote provider is configured without authentication.")
        } catch let error as DictationFailure {
            return .unavailable(error.message)
        } catch {
            return .unavailable("Remote configuration is invalid.")
        }
    }

    /// The sign-in refreshes its own token, so it is ready whenever it is
    /// saved; the detail just says when the current token lapses.
    private func chatGPTReadiness() -> ProviderReadiness {
        guard let session = chatGPTLogin() else {
            return .unavailable("Sign in with ChatGPT in Transcription settings.")
        }
        guard let token = ChatGPTAccessToken(session.accessToken), let expiresAt = token.expiresAt else {
            return .ready("Signed in to ChatGPT; the access token refreshes automatically.")
        }
        let date = expiresAt.formatted(date: .abbreviated, time: .shortened)
        return .ready(token.isExpired(at: now())
            ? "Signed in to ChatGPT. The access token expired on \(date) and will refresh automatically."
            : "Signed in to ChatGPT. The access token expires on \(date) and refreshes automatically.")
    }

    func status() -> ProviderStatus {
        ProviderStatus(readiness: readiness())
    }
}
