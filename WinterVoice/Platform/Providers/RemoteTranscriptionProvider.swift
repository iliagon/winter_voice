import CryptoKit
import Darwin
import Foundation
import Network

protocol RemoteTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: RemoteTransport {}

struct RemoteTranscriptionProvider: Sendable {
    private struct Response: Decodable { let text: String }
    private let transport: any RemoteTransport

    init(transport: any RemoteTransport = URLSession.shared) { self.transport = transport }

    static let chatGPTEndpoint = URL(string: "https://chatgpt.com/backend-api/transcribe")!
    /// chatgpt.com sits behind Cloudflare, which serves a non-JSON challenge to
    /// clients that do not look like a browser. Sending a browser User-Agent and
    /// the web Origin is what makes the transcribe endpoint return its JSON body;
    /// without them the response fails to decode ("invalid response").
    static let chatGPTUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/157.0.0.0 Safari/537.36"

    static func endpoint(for configuration: RemoteProviderConfiguration) throws -> URL {
        if configuration.kind == .chatGPTWeb { return chatGPTEndpoint }
        _ = try validatedModel(for: configuration)
        let raw = configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: raw), let host = components.host else {
            throw DictationFailure(message: "Enter a valid remote base URL.", recovery: "Use HTTPS, or explicit HTTP for localhost or a LAN address.")
        }
        guard components.user == nil, components.password == nil else {
            throw DictationFailure(message: "Remote URL credentials are not allowed.", recovery: "Enter the API key in Transcription settings instead.")
        }
        guard components.fragment == nil else {
            throw DictationFailure(message: "Remote URL fragments are not allowed.", recovery: "Remove the fragment and try again.")
        }
        let isHTTPS = components.scheme?.lowercased() == "https"
        let isHTTP = components.scheme?.lowercased() == "http"
        guard isHTTPS || (isHTTP && isLocalOrLAN(host)) else {
            throw DictationFailure(message: "That remote URL is not allowed.", recovery: "Use HTTPS. HTTP is allowed only for explicit localhost or LAN endpoints.")
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/audio/transcriptions") { path += "/audio/transcriptions" }
        components.path = path
        guard let endpoint = components.url else {
            throw DictationFailure(message: "Enter a valid remote base URL.", recovery: "Check the URL and try again.")
        }
        return endpoint
    }

    func transcribe(
        audio: RecordedAudio,
        configuration: RemoteProviderConfiguration,
        language: String?,
        apiKey: String?
    ) async throws -> String {
        let (data, response) = try await send(
            audio: audio,
            configuration: configuration,
            language: language,
            apiKey: apiKey
        )
        return try Self.decode(data: data, response: response, kind: configuration.kind)
    }

    /// Probes the given configuration without any side effects on stored
    /// settings: reachability, authentication, and response shape only.
    func testConnection(configuration: RemoteProviderConfiguration, apiKey: String?) async throws {
        let (data, response) = try await send(
            audio: Self.connectionProbeAudio,
            configuration: configuration,
            language: nil,
            apiKey: apiKey
        )
        try Self.validateConnectionTestResponse(data: data, response: response, kind: configuration.kind)
    }

    /// 0.2 s of silence: enough to satisfy providers that enforce a minimum
    /// audio duration (OpenAI rejects anything under 0.1 s).
    static var connectionProbeAudio: RecordedAudio {
        RecordedAudio(samples: [Float](repeating: 0, count: 3_200), sampleRate: 16_000)
    }

    private func send(
        audio: RecordedAudio,
        configuration: RemoteProviderConfiguration,
        language: String?,
        apiKey: String?
    ) async throws -> (Data, URLResponse) {
        let endpoint = try Self.endpoint(for: configuration)
        let request = try Self.makeRequest(
            endpoint: endpoint,
            audio: audio,
            configuration: configuration,
            language: language,
            apiKey: apiKey,
            boundary: "WinterVoice-\(UUID().uuidString)"
        )
        do { return try await transport.data(for: request) } catch {
            throw ChatGPTNetwork.mapTransportError(error, failure: DictationFailure(
                message: "Could not reach the remote provider.", recovery: "Check the endpoint and network connection."
            ))
        }
    }

    static func makeRequest(
        endpoint: URL,
        audio: RecordedAudio,
        configuration: RemoteProviderConfiguration,
        language: String?,
        apiKey: String?,
        boundary: String
    ) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let fields: [(String, String)]
        switch configuration.kind {
        case .openAICompatible:
            let model = try validatedModel(for: configuration)
            if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            // The language comes from the fixed picker list, never free text;
            // an unknown value is dropped rather than sent.
            let knownLanguage = language.flatMap { TranscriptionLanguage.isKnown($0) ? $0 : nil }
            fields = [("model", model)] + (knownLanguage.map { [("language", $0)] } ?? [])
        case .chatGPTWeb:
            guard let token = apiKey.flatMap(ChatGPTAccessToken.init) else {
                throw DictationFailure(message: "Sign in with ChatGPT first.", recovery: ChatGPTAccessToken.recovery)
            }
            request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
            if let accountID = token.accountID { request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id") }
            // Look like the web composer so Cloudflare returns the JSON body.
            request.setValue(chatGPTUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://chatgpt.com", forHTTPHeaderField: "Origin")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            // The same form the ChatGPT web composer sends; it has no
            // language field, ChatGPT always detects the language itself.
            let durationMs = Double(audio.samples.count) / audio.sampleRate * 1_000
            fields = [
                ("dictation_session_id", UUID().uuidString.lowercased()),
                ("attempt_id", UUID().uuidString.lowercased()),
                ("duration_ms", String(durationMs))
            ]
        }
        request.httpBody = MultipartAudioBody.make(audio: audio, fields: fields, boundary: boundary)
        return request
    }

    private static func validatedModel(
        for configuration: RemoteProviderConfiguration
    ) throws -> String {
        guard !containsLineBreak(configuration.model) else {
            throw DictationFailure(message: "Remote model contains an invalid line break.", recovery: "Remove line breaks and try again.")
        }
        let model = configuration.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw DictationFailure(message: "Enter a remote model name.", recovery: "Use the model identifier expected by your endpoint.")
        }
        return model
    }

    private static func containsLineBreak(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value == 0x0D || $0.value == 0x0A }
    }

    static func decode(data: Data, response: URLResponse, kind: RemoteProviderKind = .openAICompatible) throws -> String {
        let http = try validatedHTTPResponse(response)
        try validateStatus(http, kind: kind)
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data), !decoded.text.isEmpty else {
            throw DictationFailure(message: "The remote provider returned an invalid response.", recovery: "Expected an OpenAI-compatible JSON response containing text.")
        }
        return decoded.text
    }

    static func validateConnectionTestResponse(
        data: Data,
        response: URLResponse,
        kind: RemoteProviderKind = .openAICompatible
    ) throws {
        let http = try validatedHTTPResponse(response)
        try validateStatus(http, kind: kind)
        // Silence legitimately transcribes to empty text; the probe validates
        // reachability, auth, and response shape — not recognition output.
        guard (try? JSONDecoder().decode(Response.self, from: data)) != nil else {
            throw DictationFailure(message: "The remote provider returned an invalid response.", recovery: "Expected an OpenAI-compatible JSON response containing text.")
        }
    }

    private static func validatedHTTPResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw DictationFailure(message: "The remote provider returned an invalid response.", recovery: "Check provider compatibility.")
        }
        return http
    }

    private static func validateStatus(_ http: HTTPURLResponse, kind: RemoteProviderKind) throws {
        switch (http.statusCode, kind) {
        case (200..<300, _): break
        case (403, .chatGPTWeb) where http.value(forHTTPHeaderField: "cf-mitigated") != nil:
            throw DictationFailure(message: "ChatGPT blocked the request with a Cloudflare challenge.", recovery: "Try again later; the web endpoint does not accept this client right now.")
        case (401, .chatGPTWeb), (403, .chatGPTWeb):
            throw ChatGPTAccessToken.rejectedFailure
        case (401, _), (403, _):
            throw DictationFailure(message: "Remote authentication failed.", recovery: "Check the saved API key in Transcription settings.")
        case (404, _):
            throw DictationFailure(message: "Remote transcription endpoint was not found.", recovery: "Check the base URL.")
        default:
            throw DictationFailure(message: "Remote transcription failed (HTTP \(http.statusCode)).", recovery: "Check the provider configuration and try again.")
        }
    }

    static func isLocalOrLAN(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        // The host must BE an IP literal, not merely contain numeric labels:
        // "10.1.2.3.attacker.com" is a public DNS name and must not pass.
        let bracketless = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bracketless, &v6) == 1 {
            return bracketless == "::1"
        }
        var v4 = in_addr()
        guard inet_pton(AF_INET, host, &v4) == 1 else { return false }
        let address = UInt32(bigEndian: v4.s_addr)
        let octet1 = (address >> 24) & 0xFF
        let octet2 = (address >> 16) & 0xFF
        return octet1 == 10
            || octet1 == 127
            || (octet1 == 192 && octet2 == 168)
            || (octet1 == 172 && (16...31).contains(octet2))
    }
}

/// The access token from the ChatGPT sign-in: a JWT whose payload carries
/// the account id ChatGPT expects as a header and the expiry shown in
/// settings. The signature is not checked here; only ChatGPT can verify it.
struct ChatGPTAccessToken: Equatable, Sendable {
    static let recovery = "Sign in with ChatGPT again in Transcription settings."
    static let rejectedFailure = DictationFailure(message: "ChatGPT rejected the access token.", recovery: recovery)

    let value: String
    let accountID: String?
    let expiresAt: Date?

    /// Accepts the bare token or a "Bearer …" header value.
    init?(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("bearer ") {
            value = value.dropFirst("bearer ".count).trimmingCharacters(in: .whitespaces)
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
              let payload = Self.base64URLDecoded(parts[1]),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        self.value = value
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        // Only a plain UUID-like id may become a header value.
        accountID = (auth?["chatgpt_account_id"] as? String).flatMap { id in
            !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == "-") } ? id : nil
        }
        expiresAt = (claims["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }

    private static func base64URLDecoded(_ segment: Substring) -> Data? {
        var base64 = segment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

private enum MultipartAudioBody {
    static func make(audio: RecordedAudio, fields: [(String, String)], boundary: String) -> Data {
        var body = Data()
        func append(_ value: String) { body.append(Data(value.utf8)) }
        for (name, value) in fields {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        body.append(wavData(audio))
        append("\r\n--\(boundary)--\r\n")
        return body
    }

    private static func wavData(_ audio: RecordedAudio) -> Data {
        let sampleData = audio.samples.withUnsafeBytes { Data($0) }
        var data = Data()
        func ascii(_ value: String) { data.append(Data(value.utf8)) }
        func le<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; data.append(Data(bytes: &value, count: MemoryLayout<T>.size)) }
        ascii("RIFF"); le(UInt32(36 + sampleData.count)); ascii("WAVEfmt "); le(UInt32(16)); le(UInt16(3)); le(UInt16(1))
        le(UInt32(audio.sampleRate)); le(UInt32(audio.sampleRate * 4)); le(UInt16(4)); le(UInt16(32)); ascii("data"); le(UInt32(sampleData.count)); data.append(sampleData)
        return data
    }
}

// MARK: - ChatGPT via Codex OAuth

/// The tokens a ChatGPT (Codex) OAuth sign-in yields: the access token used
/// for transcription, and the refresh token that mints new ones without the
/// browser. (An id token is also returned; nothing here needs it.)
struct CodexOAuthSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
}

/// No cookie jar or cache: every ChatGPT request carries its own bearer
/// credential, and nothing from a browser session leaks in or persists.
enum ChatGPTNetwork {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// URLSession reports a cancelled task as NSURLErrorCancelled; callers
    /// want Swift's CancellationError for that, and `failure` for the rest.
    static func mapTransportError(_ error: Error, failure: DictationFailure) -> Error {
        let nsError = error as NSError
        if error is CancellationError
            || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
            return CancellationError()
        }
        return failure
    }
}

/// PKCE pair, generated exactly as the Codex CLI does: a 64-byte random
/// verifier in URL-safe base64 (no padding) and an S256 challenge.
struct CodexPKCE: Equatable, Sendable {
    let verifier: String
    let challenge: String

    init() {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        self.init(verifier: ChatGPTBase64URL.encode(Data(bytes)))
    }

    /// Test seam: a fixed verifier; the challenge is always derived from it.
    init(verifier: String) {
        self.verifier = verifier
        challenge = ChatGPTBase64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

enum ChatGPTBase64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return encode(Data(bytes))
    }
}

/// Everything the Codex CLI login flow sends — no more, no less. Values are
/// taken verbatim from the Codex login sources and the shipped binary.
enum CodexOAuth {
    static let issuer = URL(string: "https://auth.openai.com")!
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let scope = "openid profile email offline_access api.connectors.read api.connectors.invoke"
    static let originator = "codex_cli_rs"
    static let callbackPath = "/auth/callback"
    /// Preferred port first, then the CLI's own fallback.
    static let callbackPorts = [1455, 1457]

    static func redirectURI(port: Int) -> String { "http://127.0.0.1:\(port)\(callbackPath)" }

    static func authorizationURL(redirectURI: String, pkce: CodexPKCE, state: String) -> URL {
        var components = URLComponents(
            url: issuer.appendingPathComponent("oauth/authorize"), resolvingAgainstBaseURL: false
        )!
        // Order mirrors the Codex CLI's build_authorization_url.
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "originator", value: originator)
        ]
        return components.url!
    }
}

/// Exchanges an authorization code for tokens, and refreshes them, the way the
/// Codex CLI does: form-encoded POST to /oauth/token for the public client.
struct CodexOAuthClient: Sendable {
    static let tokenEndpoint = CodexOAuth.issuer.appendingPathComponent("oauth/token")
    static let sessionExpiredFailure = DictationFailure(
        message: "The ChatGPT sign-in has expired.",
        recovery: "Sign in with ChatGPT again in Transcription settings."
    )

    private let transport: any RemoteTransport

    init(transport: any RemoteTransport = ChatGPTNetwork.session) { self.transport = transport }

    func exchangeCode(_ code: String, verifier: String, redirectURI: String) async throws -> CodexOAuthSession {
        try await post(fields: [
            ("grant_type", "authorization_code"),
            ("client_id", CodexOAuth.clientID),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("code_verifier", verifier)
        ], old: nil)
    }

    func refresh(_ session: CodexOAuthSession, reason: String = "proactive_expiry") async throws -> CodexOAuthSession {
        try await post(fields: [
            ("grant_type", "refresh_token"),
            ("client_id", CodexOAuth.clientID),
            ("refresh_token", session.refreshToken),
            ("refresh_reason", reason)
        ], old: session)
    }

    static func makeRequest(fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: tokenEndpoint, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The one identifying header the Codex client adds.
        request.setValue(CodexOAuth.originator, forHTTPHeaderField: "originator")
        request.httpBody = Data(formEncoded(fields).utf8)
        return request
    }

    private func post(fields: [(String, String)], old: CodexOAuthSession?) async throws -> CodexOAuthSession {
        let request = Self.makeRequest(fields: fields)
        let data: Data
        let response: URLResponse
        do { (data, response) = try await transport.data(for: request) } catch {
            throw ChatGPTNetwork.mapTransportError(error, failure: DictationFailure(
                message: "Could not reach ChatGPT sign-in.", recovery: "Check the network connection and try again."
            ))
        }
        guard let http = response as? HTTPURLResponse else {
            throw DictationFailure(message: "ChatGPT sign-in returned an invalid response.", recovery: "Try again later.")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch http.statusCode {
        case 200..<300: break
        case 400, 401, 403:
            // A revoked, expired or reused grant cannot be recovered without
            // a new sign-in; the error is a string or an object with a code.
            if let code = Self.errorCode(json), Self.permanentGrantErrors.contains(code) {
                throw Self.sessionExpiredFailure
            }
            throw DictationFailure(message: "ChatGPT sign-in failed (HTTP \(http.statusCode)).", recovery: "Sign in with ChatGPT again in Transcription settings.")
        default:
            throw DictationFailure(message: "ChatGPT sign-in failed (HTTP \(http.statusCode)).", recovery: "Try again later.")
        }
        guard let json, let access = json["access_token"] as? String, !access.isEmpty,
              ChatGPTAccessToken(access) != nil else {
            throw DictationFailure(message: "ChatGPT sign-in returned no usable access token.", recovery: ChatGPTAccessToken.recovery)
        }
        let refresh = json["refresh_token"] as? String
        return CodexOAuthSession(
            accessToken: access,
            // A refresh response may omit the refresh token; keep the old one.
            refreshToken: (refresh?.isEmpty == false ? refresh! : old?.refreshToken) ?? ""
        )
    }

    static let permanentGrantErrors: Set<String> = [
        "invalid_grant", "refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated"
    ]

    /// `{"error":"invalid_grant"}` or `{"error":{"code":"refresh_token_expired",…}}`.
    static func errorCode(_ json: [String: Any]?) -> String? {
        if let code = json?["error"] as? String { return code }
        if let error = json?["error"] as? [String: Any] { return error["code"] as? String ?? error["type"] as? String }
        return json?["code"] as? String
    }

    private static func formEncoded(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.map { name, value in
            let n = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(n)=\(v)"
        }.joined(separator: "&")
    }
}

/// A one-shot loopback HTTP server on 127.0.0.1 that catches the OAuth
/// redirect. It binds the Codex callback port (or its fallback), hands back
/// the `redirect_uri` to use, then resolves the authorization code once the
/// browser is sent to it. State is validated here, as the Codex CLI does.
final class CodexLoopbackServer: @unchecked Sendable {
    enum CallbackOutcome: Equatable {
        case code(String)
        case failure(DictationFailure)
        case cancelled
    }

    private let queue = DispatchQueue(label: "com.iliagon.Dictation.codex-login")
    private var listener: NWListener?
    private var expectedState = ""
    private var codeContinuation: CheckedContinuation<String, Error>?
    /// Set once; kept so a callback that lands before `waitForCode` starts
    /// waiting is still delivered.
    private var outcome: CallbackOutcome?

    /// Binds a callback port and returns the matching redirect_uri.
    func bind(expectedState: String) async throws -> String {
        self.expectedState = expectedState
        var lastError: Error?
        for candidate in CodexOAuth.callbackPorts {
            do {
                try await startListener(on: candidate)
                return CodexOAuth.redirectURI(port: candidate)
            } catch {
                lastError = error
            }
        }
        throw DictationFailure(
            message: "Could not start the ChatGPT sign-in listener (\(lastError.map { "\($0)" } ?? "ports busy")).",
            recovery: "Close any ChatGPT or Codex sign-in that is already open, then try again."
        )
    }

    private func startListener(on candidate: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(candidate)) else {
                continuation.resume(throwing: DictationFailure(message: "Invalid port.", recovery: ""))
                return
            }
            let listener: NWListener
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)
                listener = try NWListener(using: parameters)
            } catch {
                continuation.resume(throwing: error)
                return
            }
            let settled = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if settled.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if settled.claim() { listener.cancel(); continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            self.listener = listener
            listener.start(queue: queue)
        }
    }

    /// Resolves once the browser hits the callback; throws on timeout, and
    /// with CancellationError when the waiting task is cancelled.
    func waitForCode(timeout: TimeInterval = 300) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let outcome = self.outcome {
                        Self.resume(continuation, with: outcome)
                        return
                    }
                    self.codeContinuation = continuation
                    self.queue.asyncAfter(deadline: .now() + timeout) {
                        self.complete(.failure(DictationFailure(
                            message: "ChatGPT sign-in timed out.",
                            recovery: "Try Sign in with ChatGPT again."
                        )))
                    }
                }
            }
        } onCancel: {
            queue.async { self.complete(.cancelled) }
        }
    }

    func stop() {
        queue.async { self.listener?.cancel(); self.listener = nil }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let line = data.flatMap { String(data: $0, encoding: .utf8) }?
                .split(separator: "\r\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            // Anything but the callback (a browser preconnect, /favicon.ico,
            // a port probe) gets a 404 and the sign-in keeps waiting, as in
            // the Codex CLI.
            guard let outcome = Self.callbackOutcome(requestLine: line, expectedState: self.expectedState) else {
                self.respondNotFound(on: connection)
                return
            }
            let ok: Bool
            if case .code = outcome { ok = true } else { ok = false }
            self.respond(on: connection, success: ok)
            self.complete(outcome)
        }
    }

    private func respondNotFound(on connection: NWConnection) {
        let head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func respond(on connection: NWConnection, success: Bool) {
        let title = success ? "Signed in to ChatGPT" : "Sign-in failed"
        let message = success
            ? "You can close this tab and return to MacVoice."
            : "Return to MacVoice and try again."
        let body = """
        <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title></head>\
        <body style="font-family:-apple-system,system-ui,sans-serif;text-align:center;padding:64px">\
        <h2>\(title)</h2><p>\(message)</p></body></html>
        """
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(success ? "200 OK" : "400 Bad Request")\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(bytes.count)\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Runs on `queue`.
    private func complete(_ outcome: CallbackOutcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        let continuation = codeContinuation
        codeContinuation = nil
        listener?.cancel()
        listener = nil
        if let continuation { Self.resume(continuation, with: outcome) }
    }

    private static func resume(_ continuation: CheckedContinuation<String, Error>, with outcome: CallbackOutcome) {
        switch outcome {
        case .code(let code): continuation.resume(returning: code)
        case .failure(let failure): continuation.resume(throwing: failure)
        case .cancelled: continuation.resume(throwing: CancellationError())
        }
    }

    /// Pure parsing + validation of the callback request line; nil when the
    /// request is not for the callback path at all.
    static func callbackOutcome(requestLine: String, expectedState: String) -> CallbackOutcome? {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2,
              let components = URLComponents(string: "http://127.0.0.1\(parts[1])"),
              components.path == CodexOAuth.callbackPath else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            let description = value("error_description") ?? error
            return .failure(DictationFailure(message: "ChatGPT sign-in was declined (\(error)).", recovery: description))
        }
        guard let state = value("state"), state == expectedState else {
            return .failure(DictationFailure(message: "ChatGPT sign-in state did not match.", recovery: "Try Sign in with ChatGPT again."))
        }
        guard let code = value("code"), !code.isEmpty else {
            return .failure(DictationFailure(message: "ChatGPT sign-in returned no code.", recovery: "Try again."))
        }
        return .code(code)
    }
}

/// A one-shot flag: the first caller to `claim()` gets true, the rest false.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

// MARK: - ChatGPT streaming dictation

/// One server event of chatgpt.com's dictation WebSocket, reduced to what the
/// client acts on. Mirrors the web composer's own event schema.
enum ChatGPTDictationEvent: Equatable, Sendable {
    case sessionStarted
    /// `session.updated` with status `closed`: every utterance is finalized.
    case sessionClosed
    /// The server asks the client to stop recording (limits reached).
    case stopRequested
    /// A revising partial: the whole text of the utterance so far.
    case segment(utteranceID: String, revision: Int, text: String)
    /// The finalized, corrected text of one utterance.
    case final(utteranceID: String, revision: Int, text: String)
    /// `transcript.failed`, or a fatal `session.error`.
    case failure(code: String, message: String)
    /// Bookkeeping the client does not act on (frame RTT, VAD, assets…).
    case ignored
}

enum ChatGPTDictationProtocol {
    static let endpoint = URL(string: "wss://chatgpt.com/backend-api/dictation/stream")!
    static let sampleRate = 48_000
    /// The web client appends 250 ms of silence before closing, so the server
    /// VAD sees the end of the last word.
    static let closingSilenceBytes = 250 * sampleRate / 1_000 * 2
    static let sessionClose = #"{"type":"session.close"}"#

    static func request(accessToken: String, attemptID: UUID) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_type", value: "web"),
            URLQueryItem(name: "dictation_surface", value: "composer"),
            URLQueryItem(name: "dictation_attempt_id", value: attemptID.uuidString.lowercased()),
        ]
        var request = URLRequest(url: components.url!)
        // The bearer token travels as a WebSocket subprotocol, exactly as the
        // browser sends it; the server answers with `chatgpt-dictation`.
        request.setValue("chatgpt-dictation, openai-bearer.\(accessToken)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        request.setValue("https://chatgpt.com", forHTTPHeaderField: "Origin")
        request.setValue(RemoteTranscriptionProvider.chatGPTUserAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    static func sessionStart(sessionID: UUID, attemptID: UUID, language: String?) -> String {
        var config: [String: Any] = [
            "input_audio_format": "pcm16",
            "sample_rate_hz": sampleRate,
            "num_channels": 1,
            "max_buffer_size_bytes": 4_194_304,
            "max_utterance_duration_ms": 30_000,
            "session_ttl_ms": 300_000,
            "provider_mode": "streaming_sse",
            // As captured from the web composer. Only finals are inserted;
            // partials still let finish() detect an utterance left unfinalized.
            "transcript_delivery_mode": "segment",
            "vad": [
                "type": "server_vad",
                "threshold": 0.5,
                "prefix_padding_ms": 300,
                "silence_duration_ms": 500,
            ] as [String: Any],
        ]
        if let language, TranscriptionLanguage.isKnown(language) { config["language"] = language }
        let message: [String: Any] = [
            "type": "session.start",
            "dictation_session_id": sessionID.uuidString.lowercased(),
            "attempt_id": attemptID.uuidString.lowercased(),
            "client_capabilities": ["server_stop_requested"],
            "config": config,
        ]
        return json(message)
    }

    static func audioAppend(_ pcm16: Data) -> String {
        json(["type": "audio.append", "audio": pcm16.base64EncodedString()])
    }

    /// The event in one text frame, or nil when the frame is not a valid
    /// event payload (the web client treats that as fatal).
    static func parse(_ text: String) -> ChatGPTDictationEvent? {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        func error() -> (String, String) {
            let error = object["error"] as? [String: Any]
            return (error?["code"] as? String ?? "stream_failed", error?["message"] as? String ?? "Dictation failed.")
        }
        switch type {
        case "session.started":
            return .sessionStarted
        case "session.updated":
            let session = object["session"] as? [String: Any]
            return session?["status"] as? String == "closed" ? .sessionClosed : .ignored
        case "session.stop_requested":
            return .stopRequested
        case "transcript.segment", "transcript.final":
            guard let utterance = object["utterance_id"] as? String,
                  let revision = (object["revision"] as? NSNumber)?.intValue,
                  let text = object["text"] as? String else { return nil }
            return type == "transcript.final"
                ? .final(utteranceID: utterance, revision: revision, text: text)
                : .segment(utteranceID: utterance, revision: revision, text: text)
        case "transcript.failed":
            let (code, message) = error()
            return .failure(code: code, message: message)
        case "session.error":
            guard object["fatal"] as? Bool == true else { return .ignored }
            let (code, message) = error()
            return .failure(code: code, message: message)
        default:
            return .ignored
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Per-utterance transcript state, as the web composer keeps it: the newest
/// partial until a final arrives, then the final wins for good.
struct DictationTranscriptAccumulator: Sendable {
    private struct Utterance: Sendable {
        var partial: (revision: Int, text: String)?
        var final: (revision: Int, text: String)?
    }

    private var order: [String] = []
    private var utterances: [String: Utterance] = [:]

    mutating func apply(_ event: ChatGPTDictationEvent) {
        switch event {
        case .segment(let id, let revision, let text):
            var utterance = entry(id)
            guard utterance.final == nil, revision >= (utterance.partial?.revision ?? 0) else { return }
            utterance.partial = (revision, text)
            utterances[id] = utterance
        case .final(let id, let revision, let text):
            var utterance = entry(id)
            guard revision >= (utterance.final?.revision ?? 0) else { return }
            utterance.final = (revision, text)
            utterance.partial = nil
            utterances[id] = utterance
        default:
            break
        }
    }

    /// Finalized utterances in order, joined by spaces.
    var finalText: String {
        order.compactMap { utterances[$0]?.final?.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Some utterance has a partial but never got its final.
    var hasUnfinalizedSpeech: Bool {
        utterances.values.contains { $0.partial != nil && $0.final == nil }
    }

    private mutating func entry(_ id: String) -> Utterance {
        if let existing = utterances[id] { return existing }
        order.append(id)
        return Utterance()
    }
}

/// The text-frame WebSocket the dictation stream talks through; a seam so
/// tests can script the server.
protocol DictationWebSocket: AnyObject, Sendable {
    func resume()
    func send(_ text: String, completion: @escaping @Sendable (Error?) -> Void)
    func receive(completion: @escaping @Sendable (Result<String, Error>) -> Void)
    func cancel()
}

final class URLSessionDictationWebSocket: DictationWebSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        // The bearer subprotocol is the only credential.
        task = ChatGPTNetwork.session.webSocketTask(with: request)
    }

    static func make(_ request: URLRequest) -> any DictationWebSocket {
        URLSessionDictationWebSocket(request: request)
    }

    func resume() { task.resume() }

    func send(_ text: String, completion: @escaping @Sendable (Error?) -> Void) {
        task.send(.string(text), completionHandler: completion)
    }

    func receive(completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        task.receive { result in
            switch result {
            case .success(.string(let text)): completion(.success(text))
            case .success(.data(let data)): completion(.success(String(decoding: data, as: UTF8.self)))
            case .success: completion(.success(""))
            case .failure(let error): completion(.failure(error))
            }
        }
    }

    func cancel() { task.cancel(with: .normalClosure, reason: nil) }
}

/// One dictation session over chatgpt.com's WebSocket. Audio appended before
/// `session.started` is queued and flushed in order. `finish()` appends the
/// closing silence, sends `session.close`, and waits for the server to report
/// the session closed, then returns the finalized text. Any failure is
/// terminal and reported once through `onFailure`; the caller falls back to
/// uploading the recorded audio.
final class ChatGPTDictationStream: @unchecked Sendable {
    enum Phase: Equatable { case idle, connecting, open, finishing, closed, failed }

    struct Timeouts: Sendable {
        var start: TimeInterval = 10
        var finish: TimeInterval = 8
    }

    private let socket: any DictationWebSocket
    private let startMessage: String
    private let timeouts: Timeouts
    private let onFailure: @Sendable (DictationFailure) -> Void
    private let onStopRequested: @Sendable () -> Void
    private let lock = NSLock()
    /// Every outbound frame goes through this serial queue, and is put on it
    /// while `lock` is held, so frames leave in exactly the order they were
    /// decided: the backlog flushed at `session.started` can never be
    /// overtaken by a frame the audio thread appends at the same moment.
    private let sendQueue = DispatchQueue(label: "WinterVoice.dictation-stream.send")
    private var phase: Phase = .idle
    private var queued: [String] = []
    private var hasAudio = false
    private var transcript = DictationTranscriptAccumulator()
    private var finishContinuation: CheckedContinuation<String, Error>?
    private var result: Result<String, Error>?

    init(
        socket: any DictationWebSocket,
        startMessage: String,
        timeouts: Timeouts = Timeouts(),
        onFailure: @escaping @Sendable (DictationFailure) -> Void = { _ in },
        onStopRequested: @escaping @Sendable () -> Void = {}
    ) {
        self.socket = socket
        self.startMessage = startMessage
        self.timeouts = timeouts
        self.onFailure = onFailure
        self.onStopRequested = onStopRequested
    }

    var currentPhase: Phase { lock.withLock { phase } }

    func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard phase == .idle else { return false }
            phase = .connecting
            return true
        }
        guard shouldStart else { return }
        socket.resume()
        lock.withLock { transmitLocked(startMessage) }
        receiveNext()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeouts.start) { [weak self] in
            guard let self, self.currentPhase == .connecting else { return }
            self.fail(DictationFailure(message: "Dictation stream timed out before session.start completed.", recovery: "Check the network connection."))
        }
    }

    /// PCM16 little-endian, 48 kHz mono. Safe to call from the audio thread.
    func append(_ pcm16: Data) {
        guard !pcm16.isEmpty else { return }
        enqueue(ChatGPTDictationProtocol.audioAppend(pcm16), isAudio: true)
    }

    func finish() async throws -> String {
        let closing = lock.withLock { () -> Bool in
            guard phase == .connecting || phase == .open else { return false }
            if hasAudio {
                let silence = Data(count: ChatGPTDictationProtocol.closingSilenceBytes)
                enqueueLocked(ChatGPTDictationProtocol.audioAppend(silence), isAudio: true)
            }
            enqueueLocked(ChatGPTDictationProtocol.sessionClose, isAudio: false)
            phase = .finishing
            return true
        }
        if closing {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeouts.finish) { [weak self] in
                guard let self, self.currentPhase == .finishing else { return }
                self.fail(DictationFailure(message: "Dictation stream timed out while closing the session.", recovery: "Check the network connection."))
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = lock.withLock { () -> Result<String, Error>? in
                    if let result { return result }
                    if phase == .idle { return .failure(DictationFailure(message: "Dictation stream was never started.", recovery: "Try dictating again.")) }
                    if finishContinuation != nil { return .failure(DictationFailure(message: "Dictation stream is already finishing.", recovery: "Try dictating again.")) }
                    finishContinuation = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        let continuation = lock.withLock { () -> CheckedContinuation<String, Error>? in
            guard phase != .closed, phase != .failed else { return nil }
            phase = .failed
            queued = []
            result = .failure(CancellationError())
            defer { finishContinuation = nil }
            return finishContinuation
        }
        socket.cancel()
        continuation?.resume(throwing: CancellationError())
    }

    // MARK: Private

    private func enqueue(_ message: String, isAudio: Bool) {
        lock.withLock { enqueueLocked(message, isAudio: isAudio) }
    }

    /// Caller holds `lock`.
    private func enqueueLocked(_ message: String, isAudio: Bool) {
        switch phase {
        case .connecting:
            if isAudio { hasAudio = true }
            queued.append(message)
        case .open:
            if isAudio { hasAudio = true }
            transmitLocked(message)
        default:
            break
        }
    }

    /// Caller holds `lock`; the send itself runs on `sendQueue`, so a
    /// socket that completes synchronously cannot re-enter the lock.
    private func transmitLocked(_ message: String) {
        let socket = socket
        sendQueue.async { [weak self] in
            socket.send(message) { [weak self] error in
                guard let error, let self else { return }
                self.fail(DictationFailure(message: "Dictation stream send failed.", recovery: error.localizedDescription))
            }
        }
    }

    private func receiveNext() {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let text):
                if self.handle(text) { self.receiveNext() }
            case .failure(let error):
                self.fail(DictationFailure(message: "Dictation stream disconnected.", recovery: error.localizedDescription))
            }
        }
    }

    /// Returns whether to keep reading.
    private func handle(_ text: String) -> Bool {
        guard let event = ChatGPTDictationProtocol.parse(text) else {
            fail(DictationFailure(message: "Dictation stream returned an invalid event payload.", recovery: "Try dictating again."))
            return false
        }
        switch event {
        case .sessionStarted:
            lock.withLock {
                guard phase == .connecting || phase == .finishing else { return }
                if phase == .connecting { phase = .open }
                queued.forEach(transmitLocked)
                queued = []
            }
            return true
        case .segment, .final:
            lock.withLock { transcript.apply(event) }
            return true
        case .stopRequested:
            onStopRequested()
            return true
        case .failure(let code, let message):
            fail(DictationFailure(message: message, recovery: "ChatGPT dictation error (\(code))."))
            return false
        case .sessionClosed:
            let outcome = lock.withLock { () -> (CheckedContinuation<String, Error>?, Result<String, Error>)? in
                guard phase == .finishing else { return nil }
                let result: Result<String, Error> = transcript.hasUnfinalizedSpeech
                    ? .failure(DictationFailure(message: "Dictation stream closed before all speech was finalized.", recovery: "Try dictating again."))
                    : .success(transcript.finalText)
                phase = result.isSuccess ? .closed : .failed
                self.result = result
                defer { finishContinuation = nil }
                return (finishContinuation, result)
            }
            guard let outcome else {
                fail(DictationFailure(message: "Dictation closed before finalization was requested.", recovery: "Try dictating again."))
                return false
            }
            socket.cancel()
            if case .failure(let error as DictationFailure) = outcome.1 { onFailure(error) }
            outcome.0?.resume(with: outcome.1)
            return false
        case .ignored:
            return true
        }
    }

    private func fail(_ failure: DictationFailure) {
        let continuation = lock.withLock { () -> (CheckedContinuation<String, Error>?)? in
            guard phase != .closed, phase != .failed else { return nil }
            phase = .failed
            queued = []
            result = .failure(failure)
            defer { finishContinuation = nil }
            return .some(finishContinuation)
        }
        guard let continuation else { return }
        socket.cancel()
        onFailure(failure)
        continuation?.resume(throwing: failure)
    }
}

private extension Result {
    var isSuccess: Bool { if case .success = self { true } else { false } }
}
