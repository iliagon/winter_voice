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
    @Published private(set) var hasAPIKey: Bool
    /// A ChatGPT session cookie is saved, so the access token refreshes itself.
    @Published private(set) var hasChatGPTSession: Bool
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
    private let credentials: CredentialStoring
    private let sessionCredentials: CredentialStoring
    private let loginCredentials: CredentialStoring
    private let sessionRefresher: ChatGPTSessionRefresher
    private let oauthClient: CodexOAuthClient
    private let now: () -> Date
    private var chatGPTRefresh: Task<ChatGPTAccessToken, Error>?
    private var chatGPTLoginRefresh: Task<CodexOAuthSession, Error>?

    /// A saved token with less than this left is replaced before use, so a
    /// dictation never starts on a token about to lapse and the session
    /// cookie is exercised (and rotated) well before it could go stale.
    static let chatGPTRefreshMargin: TimeInterval = 24 * 60 * 60

    init(
        defaults: UserDefaults = .standard,
        credentials: CredentialStoring = FileCredentialStore(),
        sessionCredentials: CredentialStoring = FileCredentialStore(fileName: "chatgpt-session-cookie"),
        loginCredentials: CredentialStoring = FileCredentialStore(fileName: "chatgpt-codex-oauth"),
        sessionRefresher: ChatGPTSessionRefresher = .init(),
        oauthClient: CodexOAuthClient = .init(),
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.credentials = credentials
        self.sessionCredentials = sessionCredentials
        self.loginCredentials = loginCredentials
        self.sessionRefresher = sessionRefresher
        self.oauthClient = oauthClient
        self.now = now
        hasChatGPTSession = ((try? sessionCredentials.read()) ?? nil).flatMap(ChatGPTSessionCookie.init) != nil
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

    // MARK: ChatGPT session

    func saveChatGPTSession(_ cookie: ChatGPTSessionCookie) throws {
        try sessionCredentials.write(cookie.header)
        hasChatGPTSession = true
    }

    func removeChatGPTSession() throws {
        try sessionCredentials.delete()
        hasChatGPTSession = false
    }

    func chatGPTSessionCookie() -> ChatGPTSessionCookie? {
        ((try? sessionCredentials.read()) ?? nil).flatMap(ChatGPTSessionCookie.init)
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

    /// An access token from the saved sign-in, refreshed via its refresh token
    /// when it is close to expiry or was just `rejected`. Concurrent callers
    /// share one refresh; a failed refresh still falls back to a saved token
    /// that is still valid.
    private func chatGPTLoginAccessToken(_ session: CodexOAuthSession, rejected: String?) async throws -> String {
        let saved = ChatGPTAccessToken(session.accessToken)
        let usable = saved.flatMap { $0.value != rejected && !$0.isExpired(at: now()) ? $0 : nil }
        if let usable, let expiresAt = usable.expiresAt,
           expiresAt.timeIntervalSince(now()) > Self.chatGPTRefreshMargin {
            return usable.value
        }
        do {
            return try await refreshChatGPTLogin(session).accessToken
        } catch let failure as DictationFailure {
            if let usable { return usable.value }
            throw failure
        }
    }

    private func refreshChatGPTLogin(_ session: CodexOAuthSession) async throws -> CodexOAuthSession {
        if let chatGPTLoginRefresh { return try await chatGPTLoginRefresh.value }
        let client = oauthClient
        let task = Task { [weak self] () throws -> CodexOAuthSession in
            defer { self?.chatGPTLoginRefresh = nil }
            do {
                let refreshed = try await client.refresh(session)
                try? self?.loginCredentials.write(Self.encodeLogin(refreshed))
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

    /// An access token to send to ChatGPT. The saved one is used while it
    /// has more than a day left; otherwise, or when ChatGPT just `rejected`
    /// it, a new one is minted from the saved session cookie. Concurrent
    /// callers share one refresh. A failed refresh still falls back to a
    /// saved token that has not expired and was not rejected.
    func chatGPTAccessToken(rejected: String? = nil) async throws -> String {
        // A saved OAuth sign-in takes precedence: it refreshes itself.
        if let session = chatGPTLogin() {
            return try await chatGPTLoginAccessToken(session, rejected: rejected)
        }
        let saved = ((try? credentials.read()) ?? nil).flatMap(ChatGPTAccessToken.init)
        let usable = saved.flatMap { token in
            token.value != rejected && !token.isExpired(at: now()) ? token : nil
        }
        if let usable, let expiresAt = usable.expiresAt,
           expiresAt.timeIntervalSince(now()) > Self.chatGPTRefreshMargin {
            return usable.value
        }
        if let usable, usable.expiresAt == nil { return usable.value }
        guard let cookie = chatGPTSessionCookie() else {
            if let usable { return usable.value }
            if rejected != nil { throw ChatGPTAccessToken.rejectedFailure }
            throw DictationFailure(
                message: "Paste a ChatGPT access token or session cookie.",
                recovery: ChatGPTSessionCookie.recovery
            )
        }
        do {
            return try await refreshChatGPTAccessToken(cookie: cookie, failedToken: saved).value
        } catch let failure as DictationFailure {
            if let usable { return usable.value }
            throw failure
        }
    }

    /// Mints a token from a cookie that is not saved (a settings draft)
    /// without storing either.
    func previewChatGPTAccessToken(cookie: ChatGPTSessionCookie) async throws -> String {
        try await sessionRefresher.refresh(cookie: cookie).token.value
    }

    private func refreshChatGPTAccessToken(
        cookie: ChatGPTSessionCookie,
        failedToken: ChatGPTAccessToken?
    ) async throws -> ChatGPTAccessToken {
        if let chatGPTRefresh { return try await chatGPTRefresh.value }
        let refresher = sessionRefresher
        let task = Task { [weak self] () throws -> ChatGPTAccessToken in
            defer { self?.chatGPTRefresh = nil }
            do {
                let refreshed = try await refresher.refresh(cookie: cookie, failedToken: failedToken)
                self?.storeRefreshed(refreshed, previous: cookie)
                return refreshed.token
            } catch let failure as DictationFailure where failure == ChatGPTSessionRefresher.sessionExpiredFailure {
                // The cookie can mint nothing more; keep it from being retried.
                try? self?.removeChatGPTSession()
                throw failure
            }
        }
        chatGPTRefresh = task
        return try await task.value
    }

    private func storeRefreshed(_ refreshed: ChatGPTSessionRefresher.Refreshed, previous: ChatGPTSessionCookie) {
        // Persisting is best effort: the token is used either way.
        try? credentials.write(refreshed.token.value)
        hasAPIKey = true
        if refreshed.cookie != previous { try? sessionCredentials.write(refreshed.cookie.header) }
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

    /// Without a session cookie the token expires after about ten days and
    /// cannot be refreshed, so an expired one blocks dictation before
    /// recording instead of after it. With one, the token is refreshed on use.
    private func chatGPTReadiness() -> ProviderReadiness {
        if let session = chatGPTLogin() {
            guard let expiresAt = ChatGPTAccessToken(session.accessToken)?.expiresAt else {
                return .ready("Signed in to ChatGPT; the access token refreshes automatically.")
            }
            let date = expiresAt.formatted(date: .abbreviated, time: .shortened)
            return .ready(ChatGPTAccessToken(session.accessToken)!.isExpired(at: now())
                ? "Signed in to ChatGPT. The access token expired on \(date) and will refresh automatically."
                : "Signed in to ChatGPT. The access token expires on \(date) and refreshes automatically.")
        }
        if hasChatGPTSession {
            let token = ((try? credentials.read()) ?? nil).flatMap(ChatGPTAccessToken.init)
            guard let expiresAt = token?.expiresAt else {
                return .ready("ChatGPT transcription is configured with a saved session; the access token refreshes automatically.")
            }
            let date = expiresAt.formatted(date: .abbreviated, time: .shortened)
            return .ready(token!.isExpired(at: now())
                ? "ChatGPT transcription is configured. The access token expired on \(date) and will refresh automatically from the saved session."
                : "ChatGPT transcription is configured. The access token expires on \(date) and refreshes automatically from the saved session.")
        }
        guard let raw = (try? credentials.read()) ?? nil else {
            return .unavailable("Paste a ChatGPT access token in Transcription settings.")
        }
        guard let token = ChatGPTAccessToken(raw) else {
            return .unavailable("The saved credential is not a ChatGPT access token.")
        }
        guard let expiresAt = token.expiresAt else {
            return .ready("ChatGPT transcription is configured with a saved access token.")
        }
        let date = expiresAt.formatted(date: .abbreviated, time: .shortened)
        return token.isExpired(at: now())
            ? .unavailable("The ChatGPT access token expired on \(date). Paste a fresh one in Transcription settings.")
            : .ready("ChatGPT transcription is configured. The access token expires on \(date).")
    }

    func status() -> ProviderStatus {
        ProviderStatus(readiness: readiness())
    }
}
