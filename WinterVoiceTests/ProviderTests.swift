import Foundation
import XCTest
@testable import WinterVoice

@MainActor
final class ProviderConfigurationTests: XCTestCase {
    func testConfiguredTranscriberRoutesAudioAndLanguageToRemoteProvider() async throws {
        let suite = "RemoteRoutingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderConfigurationStore(defaults: defaults, credentials: CredentialStoreSpy())
        try store.saveRemote(.init(baseURL: "https://host.example/v1", model: "m"), apiKey: "secret")
        store.languageCode = "ru"
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"héllo wörld"}"#)
        let subject = ConfiguredTranscriber(
            recorder: AudioRecorderSpy(samples: [0.1, -0.1]),
            configuration: store,
            remoteProvider: RemoteTranscriptionProvider(transport: transport)
        )

        XCTAssertNoThrow(try subject.validateConfiguration())
        try await subject.start()
        let transcription = try await subject.stop()
        XCTAssertEqual(transcription, "héllo wörld")
        let capturedRequest = await transport.capturedRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"language\"\r\n\r\nru"))
    }

    func testUnconfiguredRemoteFailsValidationBeforeRecording() throws {
        let suite = "RemoteValidationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let subject = ConfiguredTranscriber(
            recorder: AudioRecorderSpy(),
            configuration: ProviderConfigurationStore(defaults: defaults, credentials: CredentialStoreSpy())
        )

        XCTAssertThrowsError(try subject.validateConfiguration()) { error in
            XCTAssertEqual(
                (error as? DictationFailure)?.message,
                "Remote transcription provider is not configured."
            )
        }
    }

    func testLanguageSelectionPersistsAndAdoptsLegacyRemoteLanguage() throws {
        let suite = "LanguagePersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderConfigurationStore(defaults: defaults, credentials: CredentialStoreSpy())
        XCTAssertNil(store.languageCode, "A fresh install defaults to auto-detect")
        store.languageCode = "vi"
        XCTAssertEqual(
            ProviderConfigurationStore(defaults: defaults, credentials: CredentialStoreSpy()).languageCode,
            "vi"
        )
        store.languageCode = nil
        XCTAssertNil(
            ProviderConfigurationStore(defaults: defaults, credentials: CredentialStoreSpy()).languageCode,
            "Returning to auto-detect must persist, not fall back to the legacy value"
        )

        // Pre-picker installs stored a free-text code inside the remote JSON;
        // a known code is adopted once, junk is dropped.
        for (legacy, expected) in [("VI ", "vi"), ("Vietnamese please", nil)] {
            let legacySuite = "\(suite).\(expected ?? "junk")"
            let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
            defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
            let json = #"{"baseURL":"https://host.example/v1","model":"m","language":"\#(legacy)"}"#
            legacyDefaults.set(Data(json.utf8), forKey: "transcription.remote.configuration")
            let migrated = ProviderConfigurationStore(defaults: legacyDefaults, credentials: CredentialStoreSpy())
            XCTAssertEqual(migrated.languageCode, expected)
            XCTAssertEqual(migrated.remote.model, "m", "Migration must not disturb the remote configuration")
        }
    }

    func testRemoteConfigurationAndCredentialPersistAtTheirOwnedStores() throws {
        let suite = "ProviderConfigurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = CredentialStoreSpy()
        let subject = ProviderConfigurationStore(defaults: defaults, credentials: credentials)

        try subject.saveRemote(
            .init(baseURL: "https://host.example/v1", model: "transcriber"),
            apiKey: "secret"
        )
        let restored = ProviderConfigurationStore(defaults: defaults, credentials: credentials)

        XCTAssertEqual(restored.remote.model, "transcriber")
        XCTAssertEqual(try restored.apiKey(), "secret")
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { "\($0)".contains("secret") })
    }

    func testProviderStatusIsSingleTruthForUnconfiguredAndReadyRemote() throws {
        let suite = "ProviderStatusTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = CredentialStoreSpy()
        let store = ProviderConfigurationStore(defaults: defaults, credentials: credentials)

        XCTAssertFalse(store.status().isReady)
        try store.saveRemote(.init(baseURL: "https://host.example/v1", model: "m"), apiKey: nil)
        XCTAssertTrue(store.status().isReady)
        XCTAssertTrue(store.status().readiness.detail.contains("without authentication"))
        try store.saveRemote(.init(baseURL: "https://host.example/v1", model: "m"), apiKey: "secret")
        let remote = store.status()
        XCTAssertTrue(remote.isReady)
        XCTAssertTrue(remote.overviewSummary.contains("Transcription is ready"))
        XCTAssertTrue(remote.privacySummary.contains("configured remote endpoint"))
        XCTAssertTrue(remote.readiness.detail.contains("saved API key"))
    }

    func testExplicitCredentialRemovalChangesStatusAndSubsequentRequestIsUnauthenticated() async throws {
        let suite = "CredentialRemovalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = CredentialStoreSpy()
        let store = ProviderConfigurationStore(defaults: defaults, credentials: credentials)
        try store.saveRemote(.init(baseURL: "https://host.example/v1", model: "m"), apiKey: "secret")

        try store.saveRemote(store.remote, apiKey: nil)
        XCTAssertEqual(try store.apiKey(), "secret", "Blank ordinary save preserves the existing key")
        try store.removeAPIKey()

        XCTAssertFalse(store.hasAPIKey)
        XCTAssertNil(try store.apiKey())
        XCTAssertTrue(store.status().readiness.detail.contains("without authentication"))
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"ok"}"#)
        _ = try await RemoteTranscriptionProvider(transport: transport).transcribe(
            audio: .init(samples: [0], sampleRate: 16_000),
            configuration: store.remote,
            language: nil,
            apiKey: try store.apiKey()
        )
        let capturedRequest = await transport.capturedRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testFailedCredentialRemovalPreservesKeyAndAuthenticatedStatus() throws {
        let suite = "CredentialRemovalFailureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = CredentialStoreSpy(value: "secret", deleteError: TestFailure.expected)
        let store = ProviderConfigurationStore(defaults: defaults, credentials: credentials)
        try store.saveRemote(.init(baseURL: "https://host.example", model: "m"), apiKey: nil)

        XCTAssertThrowsError(try store.removeAPIKey())
        XCTAssertTrue(store.hasAPIKey)
        XCTAssertEqual(try store.apiKey(), "secret")
        XCTAssertTrue(store.status().readiness.detail.contains("saved API key"))
    }

    func testFileCredentialStoreRoundTripsAndDeletes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wv-credentials-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let subject = FileCredentialStore(root: root)
        XCTAssertNil(try subject.read())
        try subject.write("secret-key")
        XCTAssertEqual(try subject.read(), "secret-key")
        try subject.write("rotated")
        XCTAssertEqual(try subject.read(), "rotated")
        try subject.delete()
        XCTAssertNil(try subject.read())
        try subject.delete()
    }

    func testFileCredentialStoreWritesOwnerOnlyPermissionsAndTrimsWhitespace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wv-credentials-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let subject = FileCredentialStore(root: root)
        try subject.write("  padded-key\n")
        XCTAssertEqual(try subject.read(), "padded-key")
        let attributes = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent("remote-api-key").path
        )
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.int16Value, 0o600)
        try subject.write("   \n")
        XCTAssertNil(try subject.read())
    }
}

final class RemoteProviderTests: XCTestCase {
    func testEndpointAllowsHTTPSAndExplicitPrivateHTTPOnly() throws {
        XCTAssertEqual(
            try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "https://host.example/v1", model: "m")).path,
            "/v1/audio/transcriptions"
        )
        XCTAssertNoThrow(try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "http://192.168.1.4:9000/v1", model: "m")))
        XCTAssertThrowsError(try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "http://public.example/v1", model: "m")))
        XCTAssertThrowsError(try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "https://user:password@host.example/v1", model: "m")))
        XCTAssertThrowsError(try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "https://host.example/v1#secret", model: "m")))
        let queryEndpoint = try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "https://host.example/v1?deployment=a", model: "m"))
        XCTAssertEqual(queryEndpoint.query, "deployment=a", "Non-secret endpoint query parameters are deliberately preserved")
    }

    func testIsLocalOrLANRequiresHostToBeAnIPLiteralOrLocalName() {
        for host in ["localhost", "myhost.local", "127.0.0.1", "10.0.0.5", "192.168.1.4", "172.16.0.1", "::1", "[::1]"] {
            XCTAssertTrue(RemoteTranscriptionProvider.isLocalOrLAN(host), "Expected \(host) to count as local/LAN")
        }
        for host in ["10.1.2.3.attacker.com", "8.8.8.8", "172.32.0.1", "public.example"] {
            XCTAssertFalse(RemoteTranscriptionProvider.isLocalOrLAN(host), "Expected \(host) to be rejected")
        }
        XCTAssertThrowsError(
            try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "http://10.1.2.3.attacker.com/v1", model: "m")),
            "A public DNS name embedding a private IP must not unlock plain HTTP"
        )
        XCTAssertNoThrow(try RemoteTranscriptionProvider.endpoint(for: .init(baseURL: "http://[::1]:8080/v1", model: "m")))
    }

    func testMultipartRequestAndStandardTextResponse() async throws {
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"hello"}"#)
        let subject = RemoteTranscriptionProvider(transport: transport)
        let configuration = RemoteProviderConfiguration(baseURL: "https://host.example/v1", model: "model-a")

        let text = try await subject.transcribe(
            audio: .init(samples: [0, 0.5], sampleRate: 16_000),
            configuration: configuration,
            language: "vi",
            apiKey: "test-key"
        )

        XCTAssertEqual(text, "hello")
        let capturedRequest = await transport.request
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"model\"\r\n\r\nmodel-a"))
        XCTAssertTrue(body.contains("name=\"language\"\r\n\r\nvi"))
        XCTAssertTrue(body.contains("filename=\"audio.wav\""))
    }

    func testUnauthenticatedEndpointSendsNoAuthorizationHeader() async throws {
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"hello"}"#)
        let subject = RemoteTranscriptionProvider(transport: transport)

        _ = try await subject.transcribe(
            audio: .init(samples: [0], sampleRate: 16_000),
            configuration: .init(baseURL: "http://localhost:8080/v1", model: " local-model "),
            language: nil,
            apiKey: nil
        )

        let capturedRequest = await transport.request
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("\r\n\r\nlocal-model\r\n"))
        XCTAssertFalse(body.contains("name=\"language\""), "Auto-detect must omit the language field entirely")
    }

    func testMultipartFieldsRejectEmptyModelAndLineBreakInjection() {
        let endpoint = URL(string: "https://host.example/audio/transcriptions")!
        for configuration in [
            RemoteProviderConfiguration(baseURL: "https://host.example", model: "  "),
            RemoteProviderConfiguration(baseURL: "https://host.example", model: "\r\nmodel"),
            RemoteProviderConfiguration(baseURL: "https://host.example", model: "model\r\n--injected")
        ] {
            XCTAssertThrowsError(try RemoteTranscriptionProvider.makeRequest(
                endpoint: endpoint,
                audio: .init(samples: [0], sampleRate: 16_000),
                configuration: configuration,
                language: nil,
                apiKey: nil,
                boundary: "boundary"
            ), "Expected rejection for model=\(configuration.model.debugDescription)")
        }
    }

    func testUnknownLanguageCodeIsDroppedFromMultipartBody() throws {
        let request = try RemoteTranscriptionProvider.makeRequest(
            endpoint: URL(string: "https://host.example/audio/transcriptions")!,
            audio: .init(samples: [0], sampleRate: 16_000),
            configuration: .init(baseURL: "https://host.example", model: "model"),
            language: "vi\r\n--injected",
            apiKey: nil,
            boundary: "boundary"
        )
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertFalse(body.contains("name=\"language\""), "Codes outside the picker list must never reach the body")
    }

    func testAuthAndInvalidResponsesMapWithoutLeakingBody() async {
        for (status, body, expected) in [
            (401, "key=secret", "Remote authentication failed."),
            (200, "not-json", "The remote provider returned an invalid response.")
        ] {
            let subject = RemoteTranscriptionProvider(transport: RemoteTransportSpy(status: status, body: body))
            do {
                _ = try await subject.transcribe(
                    audio: .init(samples: [0], sampleRate: 16_000),
                    configuration: .init(baseURL: "https://host.example", model: "m"),
                    language: nil,
                    apiKey: "secret"
                )
                XCTFail("Expected failure")
            } catch let failure as DictationFailure {
                XCTAssertEqual(failure.message, expected)
                XCTAssertFalse(failure.message.contains("secret"))
            } catch { XCTFail("Unexpected error: \(error)") }
        }
    }

    func testConnectionProbeAcceptsEmptyTranscriptionAndSendsRealAudioPayload() async throws {
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":""}"#)
        let subject = RemoteTranscriptionProvider(transport: transport)

        try await subject.testConnection(
            configuration: .init(baseURL: "https://host.example/v1", model: "m"),
            apiKey: "probe-key"
        )

        XCTAssertEqual(RemoteTranscriptionProvider.connectionProbeAudio.samples.count, 3_200)
        XCTAssertEqual(RemoteTranscriptionProvider.connectionProbeAudio.sampleRate, 16_000)
        let capturedRequest = await transport.request
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer probe-key")
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertNotNil(body.range(of: Data("filename=\"audio.wav\"".utf8)))
        XCTAssertGreaterThan(body.count, 12_800, "The probe carries 0.2 s of 16 kHz audio (3,200 four-byte samples)")
    }

    func testConnectionProbeMapsAuthenticationFailureLikeTranscription() async {
        let subject = RemoteTranscriptionProvider(transport: RemoteTransportSpy(status: 401, body: "key=secret"))
        do {
            try await subject.testConnection(
                configuration: .init(baseURL: "https://host.example/v1", model: "m"),
                apiKey: "secret"
            )
            XCTFail("Expected failure")
        } catch let failure as DictationFailure {
            XCTAssertEqual(failure.message, "Remote authentication failed.")
            XCTAssertFalse(failure.message.contains("secret"))
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testConnectionProbeWithoutKeySendsNoAuthorizationHeader() async throws {
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"ok"}"#)

        try await RemoteTranscriptionProvider(transport: transport).testConnection(
            configuration: .init(baseURL: "http://localhost:8080/v1", model: "m"),
            apiKey: nil
        )

        let capturedRequest = await transport.request
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: ChatGPT web

    func testChatGPTAccessTokenParsesClaimsAndRejectsOtherCredentials() throws {
        let raw = fakeChatGPTToken(accountID: "1ec977dd-e89a-4e49", expiresAt: 2_000_000_000)
        let token = try XCTUnwrap(ChatGPTAccessToken("  Bearer \(raw)\n"))
        XCTAssertEqual(token.value, raw)
        XCTAssertEqual(token.accountID, "1ec977dd-e89a-4e49")
        XCTAssertEqual(token.expiresAt, Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertFalse(token.isExpired(at: Date(timeIntervalSince1970: 1_999_999_999)))
        XCTAssertTrue(token.isExpired(at: Date(timeIntervalSince1970: 2_000_000_000)))

        XCTAssertNil(ChatGPTAccessToken("sk-proj-abc"))
        XCTAssertNil(ChatGPTAccessToken("a.b.c"), "The payload must be JSON")
        XCTAssertNil(ChatGPTAccessToken(raw + "\r\nX-Injected: 1"))
        let injectedAccount = try XCTUnwrap(ChatGPTAccessToken(fakeChatGPTToken(accountID: "id\r\nX-Injected: 1", expiresAt: 1)))
        XCTAssertNil(injectedAccount.accountID, "Only a plain id may become a header value")
    }

    func testChatGPTRequestMatchesWebDictationForm() async throws {
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"Ça marche, ça marche.","asset_pointer":"sediment://x","asset_ttl":"30d","asset_format":"wav"}"#)
        let token = fakeChatGPTToken(accountID: "acc-1", expiresAt: 2_000_000_000)

        let text = try await RemoteTranscriptionProvider(transport: transport).transcribe(
            audio: .init(samples: [Float](repeating: 0, count: 8_000), sampleRate: 16_000),
            configuration: .init(kind: .chatGPTWeb, baseURL: "https://ignored.example", model: ""),
            language: "ru",
            apiKey: token
        )

        XCTAssertEqual(text, "Ça marche, ça marche.")
        let capturedRequest = await transport.request
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.url, RemoteTranscriptionProvider.chatGPTEndpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "chatgpt-account-id"), "acc-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), RemoteTranscriptionProvider.chatGPTUserAgent)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://chatgpt.com")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"dictation_session_id\""))
        XCTAssertTrue(body.contains("name=\"attempt_id\""))
        XCTAssertTrue(body.contains("name=\"duration_ms\"\r\n\r\n500.0\r\n"))
        XCTAssertTrue(body.contains("name=\"file\"; filename=\"audio.wav\""))
        XCTAssertFalse(body.contains("name=\"model\""))
        XCTAssertFalse(body.contains("name=\"language\""), "The web form has no language field")
    }

    func testChatGPTRequestWithoutTokenFailsBeforeNetwork() async {
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"x"}"#)
        do {
            _ = try await RemoteTranscriptionProvider(transport: transport).transcribe(
                audio: .init(samples: [0], sampleRate: 16_000),
                configuration: .init(kind: .chatGPTWeb),
                language: nil,
                apiKey: "sk-not-a-token"
            )
            XCTFail("Expected failure")
        } catch let failure as DictationFailure {
            XCTAssertEqual(failure.message, "Paste a ChatGPT access token.")
        } catch { XCTFail("Unexpected error: \(error)") }
        let request = await transport.request
        XCTAssertNil(request)
    }

    func testChatGPTFailuresMapToTokenAndCloudflareMessages() async {
        let token = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        for (status, headers, expected) in [
            (401, [String: String](), "ChatGPT rejected the access token."),
            (403, ["cf-mitigated": "challenge"], "ChatGPT blocked the request with a Cloudflare challenge.")
        ] {
            let subject = RemoteTranscriptionProvider(transport: RemoteTransportSpy(status: status, body: "<html>", headers: headers))
            do {
                try await subject.testConnection(configuration: .init(kind: .chatGPTWeb), apiKey: token)
                XCTFail("Expected failure")
            } catch let failure as DictationFailure {
                XCTAssertEqual(failure.message, expected)
            } catch { XCTFail("Unexpected error: \(error)") }
        }
    }

    func testLegacyConfigurationWithoutKindDecodesAsOpenAICompatible() throws {
        let legacy = Data(#"{"baseURL":"https://host.example/v1","model":"m"}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteProviderConfiguration.self, from: legacy)
        XCTAssertEqual(decoded, RemoteProviderConfiguration(baseURL: "https://host.example/v1", model: "m"))
        let roundTripped = try JSONDecoder().decode(
            RemoteProviderConfiguration.self,
            from: JSONEncoder().encode(RemoteProviderConfiguration(kind: .chatGPTWeb))
        )
        XCTAssertEqual(roundTripped.kind, .chatGPTWeb)
    }

    @MainActor
    func testChatGPTReadinessTracksTokenPresenceShapeAndExpiry() throws {
        let suite = "ChatGPTReadinessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = CredentialStoreSpy()
        var now = Date(timeIntervalSince1970: 1_000)
        let store = ProviderConfigurationStore(defaults: defaults, credentials: credentials, sessionCredentials: CredentialStoreSpy(), loginCredentials: CredentialStoreSpy(), now: { now })
        try store.saveRemote(.init(kind: .chatGPTWeb), apiKey: nil)

        XCTAssertEqual(store.readiness(), .unavailable("Paste a ChatGPT access token in Transcription settings."))
        credentials.value = "sk-openai-key"
        XCTAssertEqual(store.readiness(), .unavailable("The saved credential is not a ChatGPT access token."))
        credentials.value = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000)
        XCTAssertTrue(store.readiness().isReady)
        now = Date(timeIntervalSince1970: 2_000)
        XCTAssertFalse(store.readiness().isReady)
        XCTAssertTrue(store.readiness().detail.hasPrefix("The ChatGPT access token expired on"))
    }

    // MARK: ChatGPT session refresh

    func testChatGPTSessionCookieAcceptsValueOrHeaderAndKeepsOnlySessionChunks() throws {
        let bare = try XCTUnwrap(ChatGPTSessionCookie("  abc.def-ghi_\n"))
        XCTAssertEqual(bare.header, "__Secure-next-auth.session-token=abc.def-ghi_")

        let header = try XCTUnwrap(ChatGPTSessionCookie(
            "Cookie: oai-did=1; __Secure-next-auth.session-token.1=second; cf_clearance=x; __Secure-next-auth.session-token.0=first"
        ))
        XCTAssertEqual(header.header, "__Secure-next-auth.session-token.0=first; __Secure-next-auth.session-token.1=second")

        XCTAssertNil(ChatGPTSessionCookie("oai-did=1; cf_clearance=x"), "A header without the session is not a session")
        XCTAssertNil(ChatGPTSessionCookie("value\r\nX-Injected: 1"))
        XCTAssertNil(ChatGPTSessionCookie("__Secure-next-auth.session-token=a,b"))
        XCTAssertNil(ChatGPTSessionCookie(""))
    }

    func testChatGPTSessionCookieMergesRotationRechunkingAndSignOut() throws {
        func cookie(_ name: String, _ value: String, expires: Date? = nil) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: "chatgpt.com", .path: "/", .secure: "TRUE"]
            if let expires { properties[.expires] = expires }
            return HTTPCookie(properties: properties)!
        }
        let now = Date(timeIntervalSince1970: 1_000)
        let chunked = try XCTUnwrap(ChatGPTSessionCookie(
            "__Secure-next-auth.session-token.0=a; __Secure-next-auth.session-token.1=b; __Secure-next-auth.session-token.2=c"
        ))

        XCTAssertEqual(chunked.merging([cookie("other", "x")], now: now), chunked)
        let shorter = chunked.merging([
            cookie("__Secure-next-auth.session-token.0", "A"),
            cookie("__Secure-next-auth.session-token.1", "B"),
            cookie("__Secure-next-auth.session-token.2", "", expires: Date(timeIntervalSince1970: 0))
        ], now: now)
        XCTAssertEqual(shorter?.header, "__Secure-next-auth.session-token.0=A; __Secure-next-auth.session-token.1=B")
        let unchunked = chunked.merging([cookie("__Secure-next-auth.session-token", "whole")], now: now)
        XCTAssertEqual(unchunked?.header, "__Secure-next-auth.session-token=whole")
        let bare = try XCTUnwrap(ChatGPTSessionCookie("whole"))
        XCTAssertNil(bare.merging([cookie("__Secure-next-auth.session-token", "", expires: Date(timeIntervalSince1970: 0))], now: now))
    }

    func testChatGPTRefresherMirrorsWebRefreshAndKeepsRotatedCookie() async throws {
        let fresh = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        let transport = RemoteTransportSpy(
            status: 200,
            body: #"{"accessToken":"\#(fresh)","expires":"2030-01-01T00:00:00.000Z"}"#,
            headers: ["Set-Cookie": "__Secure-next-auth.session-token=rotated; Path=/; Secure; HttpOnly"]
        )
        let subject = ChatGPTSessionRefresher(transport: transport)
        let old = try XCTUnwrap(ChatGPTAccessToken(fakeChatGPTToken(accountID: "acc", expiresAt: 1_000, issuedAt: 500)))

        let refreshed = try await subject.refresh(cookie: try XCTUnwrap(ChatGPTSessionCookie("original")), failedToken: old)

        XCTAssertEqual(refreshed.token.value, fresh)
        XCTAssertEqual(refreshed.cookie.header, "__Secure-next-auth.session-token=rotated")
        let capturedRequest = await transport.capturedRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://chatgpt.com/api/auth/session?refresh=true&reason=token_expired")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "__Secure-next-auth.session-token=original")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-OpenAI-Target-Path"), "/api/auth/session")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-OpenAI-Failed-Access-Token-Iat"), "500")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testChatGPTRefresherReportsSignedOutSession() async throws {
        let subject = ChatGPTSessionRefresher(transport: RemoteTransportSpy(status: 200, body: "{}"))
        do {
            _ = try await subject.refresh(cookie: try XCTUnwrap(ChatGPTSessionCookie("gone")))
            XCTFail("An empty session must not yield a token")
        } catch let failure as DictationFailure {
            XCTAssertEqual(failure, ChatGPTSessionRefresher.sessionExpiredFailure)
        }
    }

    @MainActor
    func testChatGPTStoreRefreshesExpiringTokenFromSessionAndPersistsBoth() async throws {
        let suite = "ChatGPTRefreshTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        let transport = RemoteTransportSpy(
            status: 200,
            body: #"{"accessToken":"\#(fresh)"}"#,
            headers: ["Set-Cookie": "__Secure-next-auth.session-token=rotated; Path=/; Secure"]
        )
        let credentials = CredentialStoreSpy(value: fakeChatGPTToken(accountID: "acc", expiresAt: 1_000 + 3_600))
        let session = CredentialStoreSpy()
        let now = Date(timeIntervalSince1970: 1_000)
        let store = ProviderConfigurationStore(
            defaults: defaults,
            credentials: credentials,
            sessionCredentials: session,
            loginCredentials: CredentialStoreSpy(),
            sessionRefresher: ChatGPTSessionRefresher(transport: transport),
            now: { now }
        )
        try store.saveRemote(.init(kind: .chatGPTWeb), apiKey: nil)
        let stillValid = try XCTUnwrap(credentials.value)
        let noSession = try await store.chatGPTAccessToken()
        XCTAssertEqual(noSession, stillValid, "Without a session the saved token is used until it expires")

        try store.saveChatGPTSession(try XCTUnwrap(ChatGPTSessionCookie("original")))
        XCTAssertTrue(store.readiness().isReady)
        let token = try await store.chatGPTAccessToken()

        XCTAssertEqual(token, fresh, "A token with less than a day left is refreshed")
        XCTAssertEqual(credentials.value, fresh)
        XCTAssertEqual(session.value, "__Secure-next-auth.session-token=rotated")
        let again = try await store.chatGPTAccessToken()
        XCTAssertEqual(again, fresh)
    }

    @MainActor
    func testChatGPTTranscriberRefreshesAndRetriesOnceAfterRejection() async throws {
        let suite = "ChatGPTRetryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stale = fakeChatGPTToken(accountID: "acc", expiresAt: 1_900_000_000)
        let fresh = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        let transport = SequencedTransportSpy(responses: [
            (401, "{}"),
            (200, #"{"accessToken":"\#(fresh)"}"#),
            (200, #"{"text":"hello"}"#)
        ])
        let credentials = CredentialStoreSpy(value: stale)
        let store = ProviderConfigurationStore(
            defaults: defaults,
            credentials: credentials,
            sessionCredentials: CredentialStoreSpy(value: "__Secure-next-auth.session-token=s"),
            loginCredentials: CredentialStoreSpy(),
            sessionRefresher: ChatGPTSessionRefresher(transport: transport),
            now: { Date(timeIntervalSince1970: 1_000) }
        )
        try store.saveRemote(.init(kind: .chatGPTWeb), apiKey: nil)
        let subject = ConfiguredTranscriber(
            recorder: AudioRecorderSpy(samples: [0.1]),
            configuration: store,
            remoteProvider: RemoteTranscriptionProvider(transport: transport)
        )

        let text = try await subject.stop()

        XCTAssertEqual(text, "hello")
        XCTAssertEqual(credentials.value, fresh)
        let requests = await transport.capturedRequests()
        XCTAssertEqual(requests.map { $0.url?.path }, ["/backend-api/transcribe", "/api/auth/session", "/backend-api/transcribe"])
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer \(stale)")
        XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer \(fresh)")
    }
}

/// An unsigned JWT with the claims ChatGPT access tokens carry.
private func fakeChatGPTToken(accountID: String, expiresAt: Int, issuedAt: Int? = nil) -> String {
    func segment(_ json: [String: Any]) -> String {
        try! JSONSerialization.data(withJSONObject: json).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    var payload: [String: Any] = [
        "exp": expiresAt,
        "https://api.openai.com/auth": ["chatgpt_account_id": accountID]
    ]
    if let issuedAt { payload["iat"] = issuedAt }
    return "\(segment(["alg": "RS256"])).\(segment(payload)).signature"
}

private enum TestFailure: Error { case expected }

@MainActor
private final class AudioRecorderSpy: AudioRecording {
    private let samples: [Float]
    init(samples: [Float] = []) { self.samples = samples }
    func start() throws {}
    func stop() throws -> RecordedAudio { RecordedAudio(samples: samples, sampleRate: 16_000) }
    func cancel() {}
}

private final class CredentialStoreSpy: CredentialStoring {
    var value: String?
    var deleteError: Error?
    init(value: String? = nil, deleteError: Error? = nil) {
        self.value = value
        self.deleteError = deleteError
    }
    func read() throws -> String? { value }
    func write(_ value: String) throws { self.value = value }
    func delete() throws {
        if let deleteError { throw deleteError }
        value = nil
    }
}


private actor RemoteTransportSpy: RemoteTransport {
    let status: Int
    let body: String
    let headers: [String: String]
    private(set) var request: URLRequest?

    init(status: Int, body: String, headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        self.request = request
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (Data(body.utf8), response)
    }

    func capturedRequest() -> URLRequest? { request }
}

private actor SequencedTransportSpy: RemoteTransport {
    private var responses: [(Int, String)]
    private var requests: [URLRequest] = []

    init(responses: [(Int, String)]) { self.responses = responses }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let (status, body) = responses.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        return (Data(body.utf8), response)
    }

    func capturedRequests() -> [URLRequest] { requests }
}

final class CodexOAuthTests: XCTestCase {
    func testPKCEChallengeIsS256Base64URLOfVerifier() {
        let pkce = CodexPKCE(verifier: "winter-voice-test-verifier")
        XCTAssertEqual(pkce.challenge, "Ek5gncYndBpDLAQ2GAoQq443SiusOe4CrgT_hNcVPQs")
        let generated = CodexPKCE()
        XCTAssertGreaterThanOrEqual(generated.verifier.count, 43)
        XCTAssertFalse(generated.verifier.contains("="))
        XCTAssertFalse(generated.verifier.contains("+"))
        XCTAssertFalse(generated.verifier.contains("/"))
    }

    func testAuthorizationURLMatchesCodexParameters() throws {
        let pkce = CodexPKCE(verifier: "v")
        let url = CodexOAuth.authorizationURL(
            redirectURI: "http://127.0.0.1:1455/auth/callback", pkce: pkce, state: "the-state"
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "auth.openai.com")
        XCTAssertEqual(components.path, "/oauth/authorize")
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) })
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["client_id"], "app_EMoamEEZ73f0CkXaXp7hrann")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:1455/auth/callback")
        XCTAssertEqual(items["code_challenge"], pkce.challenge)
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["state"], "the-state")
        XCTAssertEqual(items["scope"], "openid profile email offline_access api.connectors.read api.connectors.invoke")
        XCTAssertEqual(items["id_token_add_organizations"], "true")
        XCTAssertEqual(items["codex_cli_simplified_flow"], "true")
        XCTAssertEqual(items["originator"], "codex_cli_rs")
    }

    func testExchangeCodePostsFormBodyAndParsesTokens() async throws {
        let access = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        let transport = RemoteTransportSpy(
            status: 200,
            body: #"{"access_token":"\#(access)","refresh_token":"rt-1","id_token":"idt"}"#
        )
        let client = CodexOAuthClient(transport: transport)

        let session = try await client.exchangeCode("the-code", verifier: "the-verifier", redirectURI: "http://127.0.0.1:1455/auth/callback")

        XCTAssertEqual(session, CodexOAuthSession(accessToken: access, refreshToken: "rt-1", idToken: "idt"))
        let captured = await transport.capturedRequest()
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://auth.openai.com/oauth/token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(request.value(forHTTPHeaderField: "originator"), "codex_cli_rs")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("grant_type=authorization_code"), body)
        XCTAssertTrue(body.contains("client_id=app_EMoamEEZ73f0CkXaXp7hrann"))
        XCTAssertTrue(body.contains("code=the-code"))
        XCTAssertTrue(body.contains("code_verifier=the-verifier"))
        XCTAssertTrue(body.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback"))
    }

    func testRefreshKeepsPriorRefreshTokenAndReportsExpiry() async throws {
        let access = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        let kept = CodexOAuthSession(accessToken: "old", refreshToken: "rt-keep", idToken: "idt-old")

        let noNewRefresh = CodexOAuthClient(transport: RemoteTransportSpy(status: 200, body: #"{"access_token":"\#(access)"}"#))
        let refreshed = try await noNewRefresh.refresh(kept)
        XCTAssertEqual(refreshed.refreshToken, "rt-keep", "A refresh without a new refresh_token keeps the old one")
        XCTAssertEqual(refreshed.idToken, "idt-old")
        XCTAssertEqual(refreshed.accessToken, access)

        let expired = CodexOAuthClient(transport: RemoteTransportSpy(status: 400, body: #"{"error":"invalid_grant"}"#))
        do {
            _ = try await expired.refresh(kept)
            XCTFail("invalid_grant must surface as an expired sign-in")
        } catch let failure as DictationFailure {
            XCTAssertEqual(failure, CodexOAuthClient.sessionExpiredFailure)
        }
    }

    func testLoopbackCallbackParsingValidatesStateAndCode() {
        let ok = CodexLoopbackServer.callbackOutcome(
            requestLine: "GET /auth/callback?code=abc123&state=S HTTP/1.1", expectedState: "S")
        XCTAssertEqual(ok, .code("abc123"))

        if case .failure = CodexLoopbackServer.callbackOutcome(
            requestLine: "GET /auth/callback?code=abc&state=WRONG HTTP/1.1", expectedState: "S") {} else {
            XCTFail("State mismatch must fail")
        }
        if case .failure = CodexLoopbackServer.callbackOutcome(
            requestLine: "GET /auth/callback?error=access_denied&state=S HTTP/1.1", expectedState: "S") {} else {
            XCTFail("An error param must fail")
        }
        if case .failure = CodexLoopbackServer.callbackOutcome(
            requestLine: "GET /favicon.ico HTTP/1.1", expectedState: "S") {} else {
            XCTFail("A different path must fail")
        }
    }

    @MainActor
    func testStoreUsesSignInTokenAndRefreshesItNearExpiry() async throws {
        let suite = "CodexLoginTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = fakeChatGPTToken(accountID: "acc", expiresAt: 2_000_000_000)
        let transport = RemoteTransportSpy(status: 200, body: #"{"access_token":"\#(fresh)","refresh_token":"rt-2"}"#)
        let expiringSoon = fakeChatGPTToken(accountID: "acc", expiresAt: 1_000 + 3_600)
        let login = CredentialStoreSpy(value: String(
            decoding: try JSONEncoder().encode(CodexOAuthSession(accessToken: expiringSoon, refreshToken: "rt-1", idToken: nil)),
            as: UTF8.self))
        let now = Date(timeIntervalSince1970: 1_000)
        let store = ProviderConfigurationStore(
            defaults: defaults,
            credentials: CredentialStoreSpy(),
            sessionCredentials: CredentialStoreSpy(),
            loginCredentials: login,
            oauthClient: CodexOAuthClient(transport: transport),
            now: { now }
        )
        try store.saveRemote(.init(kind: .chatGPTWeb), apiKey: nil)
        XCTAssertTrue(store.hasChatGPTLogin)
        XCTAssertTrue(store.readiness().isReady)

        let token = try await store.chatGPTAccessToken()
        XCTAssertEqual(token, fresh, "A token within the refresh margin is refreshed via the sign-in")
        let saved = try XCTUnwrap(login.value?.data(using: .utf8))
        let persisted = try JSONDecoder().decode(CodexOAuthSession.self, from: saved)
        XCTAssertEqual(persisted.accessToken, fresh)
        XCTAssertEqual(persisted.refreshToken, "rt-2")
    }

    @MainActor
    func testStoreFallsBackToValidSignInTokenWhenRefreshFails() async throws {
        let suite = "CodexLoginFallbackTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Valid for another hour, inside the 24h refresh margin so a refresh is attempted.
        let valid = fakeChatGPTToken(accountID: "acc", expiresAt: 1_000 + 3_600)
        let login = CredentialStoreSpy(value: String(
            decoding: try JSONEncoder().encode(CodexOAuthSession(accessToken: valid, refreshToken: "rt-1", idToken: nil)),
            as: UTF8.self))
        let store = ProviderConfigurationStore(
            defaults: defaults,
            credentials: CredentialStoreSpy(),
            sessionCredentials: CredentialStoreSpy(),
            loginCredentials: login,
            oauthClient: CodexOAuthClient(transport: RemoteTransportSpy(status: 500, body: "nope")),
            now: { Date(timeIntervalSince1970: 1_000) }
        )
        try store.saveRemote(.init(kind: .chatGPTWeb), apiKey: nil)
        let token = try await store.chatGPTAccessToken()
        XCTAssertEqual(token, valid, "A failed refresh still returns the still-valid token")
        XCTAssertTrue(store.hasChatGPTLogin, "A transient refresh failure must not sign the user out")
    }
}

// MARK: - Streaming dictation

final class ChatGPTDictationProtocolTests: XCTestCase {
    func testRequestCarriesBearerSubprotocolAndBrowserHeaders() throws {
        let attempt = UUID()
        let request = ChatGPTDictationProtocol.request(accessToken: "tok", attemptID: attempt)
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "wss")
        XCTAssertEqual(components.host, "chatgpt.com")
        XCTAssertEqual(components.path, "/backend-api/dictation/stream")
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) })
        XCTAssertEqual(items["client_type"], "web")
        XCTAssertEqual(items["dictation_surface"], "composer")
        XCTAssertEqual(items["dictation_attempt_id"], attempt.uuidString.lowercased())
        XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), "chatgpt-dictation, openai-bearer.tok")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://chatgpt.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), RemoteTranscriptionProvider.chatGPTUserAgent)
    }

    func testSessionStartMatchesWebConfigAndOnlySendsKnownLanguage() throws {
        let session = UUID(), attempt = UUID()
        func decode(_ text: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        let message = try decode(ChatGPTDictationProtocol.sessionStart(sessionID: session, attemptID: attempt, language: "ru"))
        XCTAssertEqual(message["type"] as? String, "session.start")
        XCTAssertEqual(message["dictation_session_id"] as? String, session.uuidString.lowercased())
        XCTAssertEqual(message["attempt_id"] as? String, attempt.uuidString.lowercased())
        XCTAssertEqual(message["client_capabilities"] as? [String], ["server_stop_requested"])
        let config = try XCTUnwrap(message["config"] as? [String: Any])
        XCTAssertEqual(config["input_audio_format"] as? String, "pcm16")
        XCTAssertEqual(config["sample_rate_hz"] as? Int, 48_000)
        XCTAssertEqual(config["num_channels"] as? Int, 1)
        XCTAssertEqual(config["provider_mode"] as? String, "streaming_sse")
        XCTAssertEqual(config["transcript_delivery_mode"] as? String, "segment")
        XCTAssertEqual(config["language"] as? String, "ru")
        XCTAssertNil(config["session_asset_mode"])
        XCTAssertEqual((config["vad"] as? [String: Any])?["type"] as? String, "server_vad")

        let unknown = try decode(ChatGPTDictationProtocol.sessionStart(sessionID: session, attemptID: attempt, language: "xx-not-a-language"))
        XCTAssertNil((unknown["config"] as? [String: Any])?["language"])
    }

    func testAudioAppendIsBase64PCM() throws {
        let text = ChatGPTDictationProtocol.audioAppend(Data([1, 2, 3, 4]))
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(message["type"] as? String, "audio.append")
        XCTAssertEqual(message["audio"] as? String, "AQIDBA==")
    }

    func testParsesServerEvents() {
        typealias P = ChatGPTDictationProtocol
        XCTAssertEqual(P.parse(#"{"sequence_no":1,"type":"session.started","session":{"status":"active"}}"#), .sessionStarted)
        XCTAssertEqual(P.parse(#"{"type":"session.updated","session":{"status":"active"}}"#), .ignored)
        XCTAssertEqual(P.parse(#"{"type":"session.updated","session":{"status":"closed"}}"#), .sessionClosed)
        XCTAssertEqual(P.parse(#"{"type":"session.stop_requested","reason":"limit","grace_period_ms":500}"#), .stopRequested)
        XCTAssertEqual(
            P.parse(#"{"type":"transcript.segment","utterance_id":"u","revision":3,"text":" Раз, два"}"#),
            .segment(utteranceID: "u", revision: 3, text: " Раз, два")
        )
        XCTAssertEqual(
            P.parse(#"{"type":"transcript.final","utterance_id":"u","revision":4,"text":"Раз, два."}"#),
            .final(utteranceID: "u", revision: 4, text: "Раз, два.")
        )
        XCTAssertEqual(
            P.parse(#"{"type":"transcript.failed","error":{"code":"provider_error","message":"boom","retryable":false}}"#),
            .failure(code: "provider_error", message: "boom")
        )
        XCTAssertEqual(P.parse(#"{"type":"session.error","fatal":false,"error":{"code":"c","message":"m","retryable":true}}"#), .ignored)
        XCTAssertEqual(P.parse(#"{"type":"session.error","fatal":true,"error":{"code":"c","message":"m","retryable":true}}"#), .failure(code: "c", message: "m"))
        XCTAssertEqual(P.parse(#"{"type":"audio.frame_processed","rtt_sample_id":0}"#), .ignored)
        XCTAssertNil(P.parse("not json"))
        XCTAssertNil(P.parse(#"{"type":"transcript.final","utterance_id":"u"}"#))
    }

    func testAccumulatorKeepsFinalsInUtteranceOrderAndIgnoresStaleRevisions() {
        var transcript = DictationTranscriptAccumulator()
        transcript.apply(.segment(utteranceID: "a", revision: 1, text: " Раз"))
        transcript.apply(.segment(utteranceID: "b", revision: 1, text: " три"))
        XCTAssertTrue(transcript.hasUnfinalizedSpeech)
        XCTAssertEqual(transcript.finalText, "")
        transcript.apply(.final(utteranceID: "b", revision: 2, text: "Три."))
        transcript.apply(.final(utteranceID: "a", revision: 5, text: " Раз, два. "))
        transcript.apply(.segment(utteranceID: "a", revision: 6, text: " late partial"))
        transcript.apply(.final(utteranceID: "a", revision: 4, text: "stale"))
        XCTAssertFalse(transcript.hasUnfinalizedSpeech)
        XCTAssertEqual(transcript.finalText, "Раз, два. Три.")
    }

    func testPCM16EncodingClampsAndIsLittleEndian() {
        let samples: [Float] = [0, 1, -1, 0.5, 2, -3]
        let data = samples.withUnsafeBufferPointer { PCM16.encode($0) }
        let values = stride(from: 0, to: data.count, by: 2).map { Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8) }
        XCTAssertEqual(values, [0, 32_767, -32_768, 16_384, 32_767, -32_768])
        let boosted = [Float(0.25)].withUnsafeBufferPointer { PCM16.encode($0, gain: 2) }
        XCTAssertEqual(Int16(bitPattern: UInt16(boosted[0]) | UInt16(boosted[1]) << 8), 16_384)
    }

    func testChunkerSendsFirstAudioImmediatelyThenFullFramesThenRemainder() {
        let received = Locked<[Int]>([])
        let chunker = LivePCM16Chunker { data in received.mutate { $0.append(data.count) } }
        chunker.append(Data(count: 256))
        chunker.append(Data(count: 3_000))
        chunker.append(Data(count: 3_000))
        chunker.flush()
        XCTAssertEqual(received.value, [256, 4_096, 1_904])
    }
}

final class ChatGPTDictationStreamTests: XCTestCase {
    private func makeStream(
        _ socket: ScriptedDictationSocket,
        timeouts: ChatGPTDictationStream.Timeouts = .init(),
        failures: Locked<[String]> = Locked([]),
        stops: Locked<Int> = Locked(0)
    ) -> ChatGPTDictationStream {
        ChatGPTDictationStream(
            socket: socket,
            startMessage: #"{"type":"session.start"}"#,
            timeouts: timeouts,
            onFailure: { failure in failures.mutate { $0.append(failure.message) } },
            onStopRequested: { stops.mutate { $0 += 1 } }
        )
    }

    func testQueuesAudioUntilStartedThenFinishesWithFinalText() async throws {
        let socket = ScriptedDictationSocket()
        let stream = makeStream(socket)
        stream.start()
        stream.append(Data([1, 0]))
        try await waitUntil { socket.sentTypes == ["session.start"] }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(socket.sentTypes, ["session.start"], "audio waits for session.started")
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        try await waitUntil { socket.sentTypes == ["session.start", "audio.append"] }
        stream.append(Data([2, 0]))
        socket.deliver(#"{"type":"transcript.segment","utterance_id":"u","revision":1,"text":" Раз"}"#)

        async let text = stream.finish()
        try await waitUntil { socket.sentTypes.last == "session.close" }
        XCTAssertEqual(socket.sentTypes, ["session.start", "audio.append", "audio.append", "audio.append", "session.close"])
        XCTAssertEqual(socket.lastAudioBytes, ChatGPTDictationProtocol.closingSilenceBytes, "250 ms of silence precedes close")
        socket.deliver(#"{"type":"transcript.final","utterance_id":"u","revision":2,"text":"Раз."}"#)
        socket.deliver(#"{"type":"session.updated","session":{"status":"closed"}}"#)
        let result = try await text
        XCTAssertEqual(result, "Раз.")
        XCTAssertEqual(stream.currentPhase, .closed)
    }

    func testFinishBeforeStartedFlushesQueueAndClose() async throws {
        let socket = ScriptedDictationSocket()
        let stream = makeStream(socket)
        stream.start()
        stream.append(Data([1, 0]))
        async let text = stream.finish()
        try await waitUntil { stream.currentPhase == .finishing && socket.sentTypes == ["session.start"] }
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        try await waitUntil { socket.sentTypes.last == "session.close" }
        XCTAssertEqual(socket.sentTypes, ["session.start", "audio.append", "audio.append", "session.close"])
        socket.deliver(#"{"type":"transcript.final","utterance_id":"u","revision":1,"text":"ok"}"#)
        socket.deliver(#"{"type":"session.updated","session":{"status":"closed"}}"#)
        let result = try await text
        XCTAssertEqual(result, "ok")
    }

    func testDisconnectReportsFailureOnceAndFailsFinish() async throws {
        let socket = ScriptedDictationSocket()
        let failures = Locked<[String]>([])
        let stream = makeStream(socket, failures: failures)
        stream.start()
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        socket.failReceive()
        try await waitUntil { stream.currentPhase == .failed }
        XCTAssertEqual(failures.value, ["Dictation stream disconnected."])
        XCTAssertTrue(socket.isCancelled)
        do {
            _ = try await stream.finish()
            XCTFail("finish must fail after a disconnect")
        } catch {}
        XCTAssertEqual(failures.value.count, 1)
    }

    func testUnfinalizedSpeechAtCloseFails() async throws {
        let socket = ScriptedDictationSocket()
        let stream = makeStream(socket)
        stream.start()
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        socket.deliver(#"{"type":"transcript.segment","utterance_id":"u","revision":1,"text":"half"}"#)
        async let text = stream.finish()
        try await waitUntil { socket.sentTypes.last == "session.close" }
        socket.deliver(#"{"type":"session.updated","session":{"status":"closed"}}"#)
        do {
            _ = try await text
            XCTFail("an utterance without a final must fail")
        } catch let failure as DictationFailure {
            XCTAssertEqual(failure.message, "Dictation stream closed before all speech was finalized.")
        }
    }

    func testServerStopRequestAndFatalErrors() async throws {
        let socket = ScriptedDictationSocket()
        let stops = Locked(0)
        let failures = Locked<[String]>([])
        let stream = makeStream(socket, failures: failures, stops: stops)
        stream.start()
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        socket.deliver(#"{"type":"session.stop_requested","reason":"max_duration","grace_period_ms":1000}"#)
        try await waitUntil { stops.value == 1 }
        socket.deliver(#"{"type":"session.error","fatal":true,"error":{"code":"x","message":"Fatal","retryable":false}}"#)
        try await waitUntil { stream.currentPhase == .failed }
        XCTAssertEqual(failures.value, ["Fatal"])
    }

    func testStartAndFinishTimeouts() async throws {
        let quiet = ScriptedDictationSocket()
        let failures = Locked<[String]>([])
        let stalled = makeStream(quiet, timeouts: .init(start: 0.05, finish: 0.05), failures: failures)
        stalled.start()
        try await waitUntil { stalled.currentPhase == .failed }
        XCTAssertEqual(failures.value, ["Dictation stream timed out before session.start completed."])

        let slow = ScriptedDictationSocket()
        let closing = makeStream(slow, timeouts: .init(start: 5, finish: 0.05))
        closing.start()
        slow.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        do {
            _ = try await closing.finish()
            XCTFail("finish must time out without session closed")
        } catch let failure as DictationFailure {
            XCTAssertEqual(failure.message, "Dictation stream timed out while closing the session.")
        }
    }

    func testBacklogFlushIsNeverOvertakenByConcurrentAudio() async throws {
        let socket = ScriptedDictationSocket()
        let stream = makeStream(socket)
        stream.start()
        func frame(_ index: UInt16) -> Data { withUnsafeBytes(of: index.littleEndian) { Data($0) } }
        for index in 0..<200 { stream.append(frame(UInt16(index))) }
        let producer = Task.detached {
            for index in 200..<400 { stream.append(frame(UInt16(index))) }
        }
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        await producer.value
        try await waitUntil { socket.sentTypes.count == 401 }
        let order = socket.sent.dropFirst().compactMap { text -> Int? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let audio = (object["audio"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return Int(UInt16(audio[0]) | UInt16(audio[1]) << 8)
        }
        XCTAssertEqual(order, Array(0..<400))
    }

    func testCancelledSessionReleasesConnectWaiters() async {
        let session = LiveDictationSession()
        let waiter = Task { await session.waitUntilConnectAttempted() }
        try? await Task.sleep(for: .milliseconds(20))
        session.cancel()
        await waiter.value
        XCTAssertTrue(session.isCancelled)
        session.receive(Data([1, 2]))
        let stream = ChatGPTDictationStream(socket: ScriptedDictationSocket(), startMessage: "{}")
        session.attach(stream)
        XCTAssertNil(session.stream, "a cancelled session never adopts a stream")
        XCTAssertEqual(stream.currentPhase, .failed, "the late stream is shut down")
    }

    func testCancelResumesPendingFinish() async throws {
        let socket = ScriptedDictationSocket()
        let stream = makeStream(socket)
        stream.start()
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        let task = Task { try await stream.finish() }
        try await waitUntil { socket.sentTypes.last == "session.close" }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancel must end finish")
        } catch is CancellationError {}
    }
}

@MainActor
final class StreamingTranscriberTests: XCTestCase {
    private func makeStore() throws -> (ProviderConfigurationStore, () -> Void) {
        let suite = "StreamingTranscriberTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let token = fakeChatGPTToken(accountID: "acct", expiresAt: 10_000_000)
        let store = ProviderConfigurationStore(
            defaults: defaults,
            credentials: CredentialStoreSpy(value: token),
            sessionCredentials: CredentialStoreSpy(),
            loginCredentials: CredentialStoreSpy(),
            now: { Date(timeIntervalSince1970: 1_000) }
        )
        try store.saveRemote(.init(kind: .chatGPTWeb), apiKey: nil)
        store.languageCode = "ru"
        return (store, { defaults.removePersistentDomain(forName: suite) })
    }

    func testStreamsLiveAudioAndReturnsFinalWithoutUploading() async throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        let socket = ScriptedDictationSocket()
        let requests = Locked<[URLRequest]>([])
        let recorder = LiveAudioRecorderSpy()
        let transport = RemoteTransportSpy(status: 500, body: "{}")
        let subject = ConfiguredTranscriber(
            recorder: recorder,
            configuration: store,
            remoteProvider: RemoteTranscriptionProvider(transport: transport),
            makeSocket: { request in requests.mutate { $0.append(request) }; return socket }
        )

        try await subject.start()
        recorder.emit(Data(count: 4_096))
        try await waitUntil { socket.sentTypes == ["session.start"] }
        XCTAssertTrue(requests.value.first?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol")?.hasPrefix("chatgpt-dictation, openai-bearer.") == true)
        XCTAssertTrue(socket.sent.first?.contains(#""language":"ru""#) == true)
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        try await waitUntil { socket.sentTypes == ["session.start", "audio.append"] }

        let stopping = Task { try await subject.stop() }
        try await waitUntil { socket.sentTypes.last == "session.close" }
        socket.deliver(#"{"type":"transcript.final","utterance_id":"u","revision":1,"text":"привет"}"#)
        socket.deliver(#"{"type":"session.updated","session":{"status":"closed"}}"#)
        let text = try await stopping.value
        XCTAssertEqual(text, "привет")
        let uploaded = await transport.capturedRequest()
        XCTAssertNil(uploaded, "a successful stream never uploads")
    }

    func testLostStreamReportsEventAndFallsBackToUpload() async throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        let socket = ScriptedDictationSocket()
        let recorder = LiveAudioRecorderSpy()
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"из загрузки"}"#)
        let subject = ConfiguredTranscriber(
            recorder: recorder,
            configuration: store,
            remoteProvider: RemoteTranscriptionProvider(transport: transport),
            makeSocket: { _ in socket }
        )
        var events: [TranscriberEvent] = []
        subject.setEventHandler { events.append($0) }

        try await subject.start()
        try await waitUntil { socket.sentTypes == ["session.start"] }
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        socket.failReceive()
        try await waitUntil { await MainActor.run { events == [.connectionLost] } }

        let text = try await subject.stop()
        XCTAssertEqual(text, "из загрузки")
        let uploaded = await transport.capturedRequest()
        XCTAssertEqual(uploaded?.url?.path, "/backend-api/transcribe")
    }

    func testServerStopRequestIsForwarded() async throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        let socket = ScriptedDictationSocket()
        let subject = ConfiguredTranscriber(
            recorder: LiveAudioRecorderSpy(),
            configuration: store,
            makeSocket: { _ in socket }
        )
        var events: [TranscriberEvent] = []
        subject.setEventHandler { events.append($0) }
        try await subject.start()
        try await waitUntil { socket.sentTypes == ["session.start"] }
        socket.deliver(#"{"type":"session.started","session":{"status":"active"}}"#)
        socket.deliver(#"{"type":"session.stop_requested","reason":"limit","grace_period_ms":0}"#)
        try await waitUntil { await MainActor.run { events == [.stopRequested] } }
        subject.cancel()
        XCTAssertTrue(socket.isCancelled)
    }

    func testDisabledStreamingUsesUploadOnly() async throws {
        let (store, cleanup) = try makeStore()
        defer { cleanup() }
        let suite = "StreamingOff.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: ConfiguredTranscriber.disableStreamingKey)
        let transport = RemoteTransportSpy(status: 200, body: #"{"text":"upload"}"#)
        let subject = ConfiguredTranscriber(
            recorder: LiveAudioRecorderSpy(),
            configuration: store,
            remoteProvider: RemoteTranscriptionProvider(transport: transport),
            makeSocket: { _ in XCTFail("no socket when streaming is disabled"); return ScriptedDictationSocket() },
            defaults: defaults
        )
        try await subject.start()
        let text = try await subject.stop()
        XCTAssertEqual(text, "upload")
    }
}

// MARK: Streaming test doubles

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

private func waitUntil(
    timeout: TimeInterval = 2,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("condition not met in time", file: file, line: line)
    throw TestFailure.expected
}

/// A WebSocket whose server side the test scripts: frames the client sends
/// are recorded, and server frames are delivered to pending receives.
final class ScriptedDictationSocket: DictationWebSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var sentFrames: [String] = []
    private var inbox: [Result<String, Error>] = []
    private var waiting: (@Sendable (Result<String, Error>) -> Void)?
    private var cancelled = false

    var sent: [String] { lock.withLock { sentFrames } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var sentTypes: [String] {
        sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["type"] as? String }
    }
    var lastAudioBytes: Int? {
        sent.reversed().lazy
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .first { $0["type"] as? String == "audio.append" }
            .flatMap { ($0["audio"] as? String).flatMap { Data(base64Encoded: $0)?.count } }
    }

    func resume() {}
    func send(_ text: String, completion: @escaping @Sendable (Error?) -> Void) {
        lock.withLock { sentFrames.append(text) }
        completion(nil)
    }
    func receive(completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        let next: Result<String, Error>? = lock.withLock {
            if inbox.isEmpty { waiting = completion; return nil }
            return inbox.removeFirst()
        }
        if let next { completion(next) }
    }
    func cancel() { lock.withLock { cancelled = true } }

    func deliver(_ text: String) { push(.success(text)) }
    func failReceive() { push(.failure(URLError(.networkConnectionLost))) }

    private func push(_ result: Result<String, Error>) {
        let handler: (@Sendable (Result<String, Error>) -> Void)? = lock.withLock {
            guard let waiting else { inbox.append(result); return nil }
            self.waiting = nil
            return waiting
        }
        handler?(result)
    }
}

@MainActor
private final class LiveAudioRecorderSpy: AudioRecording {
    private var sink: LiveAudioSink?
    let supportsLiveAudio = true
    func setLiveAudioSink(_ sink: LiveAudioSink?) { self.sink = sink }
    func start() throws {}
    func stop() throws -> RecordedAudio { RecordedAudio(samples: [0.1], sampleRate: 16_000) }
    func cancel() {}
    func emit(_ data: Data) { sink?(data) }
}
