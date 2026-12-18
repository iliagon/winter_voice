import AppKit
import Foundation

@MainActor
protocol RemoteConnectionTesting: AnyObject {
    func test(configuration: RemoteProviderConfiguration, apiKey: String?) async throws
}

/// Runs the ChatGPT (Codex) OAuth sign-in: opens the browser to the
/// authorization page and catches the loopback callback.
@MainActor
protocol ChatGPTSigningIn: AnyObject {
    func signIn() async throws -> CodexOAuthSession
}

@MainActor
final class CodexLoginService: ChatGPTSigningIn {
    private let client: CodexOAuthClient
    private let openURL: @MainActor (URL) -> Void

    init(client: CodexOAuthClient = .init(), openURL: @MainActor @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.client = client
        self.openURL = openURL
    }

    func signIn() async throws -> CodexOAuthSession {
        let server = CodexLoopbackServer()
        defer { server.stop() }
        let pkce = CodexPKCE()
        let state = ChatGPTBase64URL.randomState()
        let redirectURI = try await server.bind(expectedState: state)
        openURL(CodexOAuth.authorizationURL(redirectURI: redirectURI, pkce: pkce, state: state))
        let code = try await server.waitForCode()
        return try await client.exchangeCode(code, verifier: pkce.verifier, redirectURI: redirectURI)
    }
}

@MainActor
final class RemoteConnectionTester: RemoteConnectionTesting {
    private let provider: RemoteTranscriptionProvider

    init(provider: RemoteTranscriptionProvider = .init()) {
        self.provider = provider
    }

    func test(configuration: RemoteProviderConfiguration, apiKey: String?) async throws {
        try await provider.testConnection(configuration: configuration, apiKey: apiKey)
    }
}

/// Owns the Transcription page's remote-configuration flow so the view only
/// renders state and emits actions; HTTP, credential storage, and persistence never run
/// in view code.
@MainActor
final class TranscriptionSettingsController: ObservableObject {
    @Published var kind: RemoteProviderKind = .openAICompatible
    @Published var baseURL = ""
    @Published var remoteModel = ""
    @Published var apiKey = ""
    /// A typed ChatGPT session cookie; saved separately from the token.
    @Published var sessionCookie = ""
    @Published private(set) var remoteResult: String?
    @Published private(set) var isSigningIn = false

    private let configuration: ProviderConfigurationStore
    private let connectionTester: RemoteConnectionTesting
    private let chatGPTLogin: ChatGPTSigningIn
    private var testTask: Task<Void, Never>?

    init(
        configuration: ProviderConfigurationStore,
        connectionTester: RemoteConnectionTesting? = nil,
        chatGPTLogin: ChatGPTSigningIn? = nil
    ) {
        self.configuration = configuration
        self.connectionTester = connectionTester ?? RemoteConnectionTester()
        self.chatGPTLogin = chatGPTLogin ?? CodexLoginService()
    }

    /// Opens the ChatGPT sign-in in the browser and saves the resulting
    /// tokens. The access token then refreshes itself with no further steps.
    func signInWithChatGPT() {
        guard !isSigningIn else { return }
        isSigningIn = true
        remoteResult = "Opening ChatGPT sign-in in your browser…"
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSigningIn = false }
            do {
                let session = try await self.chatGPTLogin.signIn()
                try self.configuration.saveChatGPTLogin(session)
                let configured = RemoteProviderConfiguration(
                    kind: .chatGPTWeb,
                    baseURL: self.configuration.remote.baseURL,
                    model: self.configuration.remote.model
                )
                try? self.configuration.saveRemote(configured, apiKey: nil)
                self.kind = .chatGPTWeb
                self.remoteResult = "Signed in to ChatGPT."
            } catch is CancellationError {
                self.remoteResult = "ChatGPT sign-in was cancelled."
            } catch let failure as DictationFailure {
                self.remoteResult = failure.message
            } catch {
                self.remoteResult = "ChatGPT sign-in failed."
            }
        }
    }

    func signOutChatGPT() {
        do {
            try configuration.removeChatGPTLogin()
            remoteResult = "Signed out of ChatGPT."
        } catch let failure as DictationFailure {
            remoteResult = failure.message
        } catch {
            remoteResult = "Could not sign out of ChatGPT."
        }
    }

    var draft: RemoteProviderConfiguration {
        .init(kind: kind, baseURL: baseURL, model: remoteModel)
    }

    func loadRemoteDraft() {
        kind = configuration.remote.kind
        baseURL = configuration.remote.baseURL
        remoteModel = configuration.remote.model
    }

    /// The typed key as it would be stored. A ChatGPT token must parse as an
    /// access token and loses a pasted "Bearer " prefix.
    private func validatedTypedKey() throws -> String? {
        guard !apiKey.isEmpty else { return nil }
        guard kind == .chatGPTWeb else { return apiKey }
        guard let token = ChatGPTAccessToken(apiKey) else {
            throw DictationFailure(message: "That is not a ChatGPT access token.", recovery: ChatGPTAccessToken.recovery)
        }
        return token.value
    }

    private func validatedTypedSession() throws -> ChatGPTSessionCookie? {
        guard kind == .chatGPTWeb, !sessionCookie.isEmpty else { return nil }
        guard let cookie = ChatGPTSessionCookie(sessionCookie) else {
            throw DictationFailure(message: "That is not a ChatGPT session cookie.", recovery: ChatGPTSessionCookie.recovery)
        }
        return cookie
    }

    func saveRemote() {
        do {
            let typedKey = try validatedTypedKey()
            let typedSession = try validatedTypedSession()
            _ = try RemoteTranscriptionProvider.endpoint(for: draft)
            try configuration.saveRemote(draft, apiKey: typedKey)
            if let typedSession { try configuration.saveChatGPTSession(typedSession) }
            apiKey = ""
            sessionCookie = ""
            remoteResult = "Configuration saved."
        } catch let failure as DictationFailure {
            remoteResult = failure.message
        } catch {
            remoteResult = "Could not save the configuration."
        }
    }

    /// Tests the DRAFT configuration. Testing must never persist the draft or
    /// persist the typed key — only Save Configuration commits.
    func testRemoteConnection() {
        let draft = draft
        let typedKey: String
        let typedSession: ChatGPTSessionCookie?
        do {
            typedKey = try validatedTypedKey() ?? ""
            typedSession = try validatedTypedSession()
            _ = try RemoteTranscriptionProvider.endpoint(for: draft)
        } catch let failure as DictationFailure {
            remoteResult = failure.message
            return
        } catch {
            remoteResult = "Configuration is invalid."
            return
        }
        remoteResult = "Testing connection…"
        testTask?.cancel()
        testTask = Task { [weak self] in
            guard let self else { return }
            let key: String?
            if typedKey.isEmpty, draft.kind == .chatGPTWeb,
               typedSession != nil || self.configuration.hasChatGPTSession {
                // Probe the session the way dictation uses it: mint a token.
                do {
                    if let typedSession {
                        key = try await self.configuration.previewChatGPTAccessToken(cookie: typedSession)
                    } else {
                        key = try await self.configuration.chatGPTAccessToken()
                    }
                } catch let failure as DictationFailure {
                    guard !Task.isCancelled else { return }
                    self.remoteResult = failure.message
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.remoteResult = "Could not refresh the ChatGPT access token."
                    return
                }
            } else if typedKey.isEmpty {
                do {
                    key = try self.configuration.apiKey()
                } catch let failure as DictationFailure {
                    self.remoteResult = failure.message
                    return
                } catch {
                    self.remoteResult = "Could not read the API key."
                    return
                }
            } else {
                key = typedKey
            }
            do {
                try await self.connectionTester.test(configuration: draft, apiKey: key)
                guard !Task.isCancelled else { return }
                self.remoteResult = "Connected successfully. Use Save Configuration to keep these settings."
            } catch let failure as DictationFailure {
                guard !Task.isCancelled else { return }
                self.remoteResult = failure.message
            } catch {
                guard !Task.isCancelled else { return }
                self.remoteResult = "Connection test failed."
            }
        }
    }

    func removeChatGPTSession() {
        do {
            try configuration.removeChatGPTSession()
            sessionCookie = ""
            remoteResult = "Session cookie removed. The access token will no longer refresh automatically."
        } catch let failure as DictationFailure {
            remoteResult = failure.message
        } catch {
            remoteResult = "Could not remove the session cookie."
        }
    }

    func removeAPIKey() {
        do {
            try configuration.removeAPIKey()
            apiKey = ""
            remoteResult = kind == .chatGPTWeb
                ? "Access token removed."
                : "API key removed. Remote requests will use no authentication."
        } catch let failure as DictationFailure {
            remoteResult = failure.message
        } catch {
            remoteResult = "Could not remove the API key."
        }
    }
}
