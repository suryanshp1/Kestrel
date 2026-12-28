import Foundation
import Testing
@testable import KestrelApp

struct BrowserCompletenessTests {
    @Test func proxyParserInterpolatesEnvAndExtractsFields() {
        let res = SpaceProxyParser.parse(
            "http://alice:${TEST_PROXY_PASS}@proxy.example.com:8443",
            env: ["TEST_PROXY_PASS": "s3cr3t"]
        )
        guard case .success(let spec) = res else {
            Issue.record("Expected valid proxy spec")
            return
        }
        #expect(spec.kind == .http)
        #expect(spec.host == "proxy.example.com")
        #expect(spec.port == 8443)
        #expect(spec.username == "alice")
        #expect(spec.password == "s3cr3t")
    }

    @Test func proxyParserSupportsHTTPSAndSOCKS5Defaults() {
        guard case .success(let httpsSpec) = SpaceProxyParser.parse("https://gw.example.com", env: [:]) else {
            Issue.record("Expected https proxy spec")
            return
        }
        #expect(httpsSpec.kind == .https)
        #expect(httpsSpec.port == 443)

        guard case .success(let socksSpec) = SpaceProxyParser.parse("socks5://127.0.0.1", env: [:]) else {
            Issue.record("Expected socks5 proxy spec")
            return
        }
        #expect(socksSpec.kind == .socks5)
        #expect(socksSpec.port == 1080)
    }

    @Test func proxyParserRejectsMissingEnvAndInvalidSchemes() {
        #expect(SpaceProxyParser.parse("http://user:${MISSING_VAR}@proxy.example:8080", env: [:]) == .failure(.missingEnvVar("MISSING_VAR")))
        #expect(SpaceProxyParser.parse("ftp://proxy.example:21", env: [:]) == .failure(.unsupportedScheme("ftp")))
        #expect(SpaceProxyParser.parse("http://user:pass@proxy.example:99999", env: [:]) == .failure(.invalidPort))
        #expect(SpaceProxyParser.parse("http://proxy.example:8080\r\n", env: [:]) == .failure(.controlCharacters))
        #expect(SpaceProxyParser.parse("http://user:${BAD-NAME}@proxy.example:8080", env: [:]) == .failure(.invalidSyntax))
    }

    @Test func timezonePolicyValidatesIANAIdentifiers() {
        #expect(SpaceTimezonePolicy.validatedIdentifier("America/New_York") == "America/New_York")
        #expect(SpaceTimezonePolicy.validatedIdentifier("  UTC  ") == "UTC")
        #expect(SpaceTimezonePolicy.validatedIdentifier("Not/A_Zone") == nil)
        #expect(SpaceTimezonePolicy.validatedIdentifier("") == nil)
        #expect(SpaceTimezonePolicy.validatedIdentifier("UTC\n") == nil)
    }

    @Test func timezoneOverrideScriptContainsValidatedZone() {
        let js = KestrelWebScripts.timezoneOverrideJS(identifier: "Asia/Tokyo")
        #expect(js.contains("Asia\\/Tokyo") || js.contains("Asia/Tokyo"))
        #expect(js.contains("getTimezoneOffset"))
        #expect(js.contains("resolvedOptions"))
    }

    @Test func httpAuthChallengePolicyFailsClosedForAgentsAndLoops() {
        #expect(TabWebViewHost.shouldPromptForAuthChallenge(method: NSURLAuthenticationMethodHTTPBasic, previousFailureCount: 0, isAgentOwned: false))
        #expect(TabWebViewHost.shouldPromptForAuthChallenge(method: NSURLAuthenticationMethodHTTPDigest, previousFailureCount: 2, isAgentOwned: false))
        #expect(!TabWebViewHost.shouldPromptForAuthChallenge(method: NSURLAuthenticationMethodHTTPBasic, previousFailureCount: 3, isAgentOwned: false))
        #expect(!TabWebViewHost.shouldPromptForAuthChallenge(method: NSURLAuthenticationMethodHTTPBasic, previousFailureCount: 0, isAgentOwned: true))
        #expect(!TabWebViewHost.shouldPromptForAuthChallenge(method: NSURLAuthenticationMethodClientCertificate, previousFailureCount: 0, isAgentOwned: false))
    }

    @Test func netscapeBookmarkImportParsesFoldersEscapesAndRejectsUnsafeSchemes() {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p>
            <DT><H3>Engineering</H3>
            <DL><p>
                <DT><A HREF="https://example.com/docs?a=1&amp;b=2">Docs &amp; Guides</A>
                <DT><A HREF="javascript:alert(1)">XSS</A>
                <DT><A HREF="file:///etc/passwd">Local</A>
                <DT><A HREF="https://example.com/docs?a=1&amp;b=2">Duplicate</A>
            </DL><p>
            <DT><A HREF="http://iana.org">IANA</A>
        </DL><p>
        """
        let parsed = BookmarksStore.parseNetscapeHTML(html)
        #expect(parsed.count == 2)
        #expect(parsed[0].title == "Docs & Guides")
        #expect(parsed[0].url == "https://example.com/docs?a=1&b=2")
        #expect(parsed[0].folder == "Engineering")
        #expect(parsed[1].title == "IANA")
        #expect(parsed[1].url == "http://iana.org")
        #expect(parsed[1].folder == "Bookmarks")
    }

    @Test func extensionStatusLabelDistinguishesCompatibleLoadedDisabledAndUnsupported() {
        #expect(ExtensionHost.statusLabel(compatible: true, isEnabled: false, hasBundle: false) == "Compatible")
        #expect(ExtensionHost.statusLabel(compatible: true, isEnabled: true, hasBundle: false) == "Compatible")
        #expect(ExtensionHost.statusLabel(compatible: true, isEnabled: true, hasBundle: true) == "Loaded")
        #expect(ExtensionHost.statusLabel(compatible: true, isEnabled: false, hasBundle: true) == "Disabled")
        #expect(ExtensionHost.statusLabel(compatible: false, isEnabled: false, hasBundle: false) == "Unsupported")
    }

    @Test func extensionPersistenceRoundTripsDeduplicatesAndSecuresFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-ext-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = ExtensionHost.defaultPersistenceURL(in: dir)
        let extA = dir.appendingPathComponent("extA", isDirectory: true)
        let entries = [
            PersistedExtensionEntry(name: "Ext A", version: "1.0.0", manifestVersion: 3, path: extA.path, isEnabled: true, bookmarkData: nil),
            PersistedExtensionEntry(name: "Ext A Dup", version: "1.0.1", manifestVersion: 3, path: extA.path, isEnabled: false, bookmarkData: nil),
            PersistedExtensionEntry(name: "Bad Relative", version: "1.0", manifestVersion: 3, path: "relative/path", isEnabled: true, bookmarkData: nil)
        ]
        try ExtensionHost.savePersistedEntries(entries, to: file)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let loaded = ExtensionHost.loadPersistedEntries(from: file)
        #expect(loaded.count == 1)
        #expect(loaded[0].name == "Ext A")
        #expect(loaded[0].isEnabled)
        #expect(!ExtensionHost.hasExpandedPermissions(current: ["storage"], consented: nil))
        #expect(!ExtensionHost.hasExpandedPermissions(current: ["storage"], consented: ["storage", "tabs"]))
        #expect(ExtensionHost.hasExpandedPermissions(current: ["storage", "cookies"], consented: ["storage"]))
    }

    @Test func keychainCompositeKeysSupportMultiAccountAndLegacyFallback() {
        let aliceKey = KeychainAutofill.storageAccountKey(origin: "https://example.com/login", username: "alice@example.com")
        let bobKey = KeychainAutofill.storageAccountKey(origin: "https://example.com", username: "bob@example.com")
        #expect(!aliceKey.isEmpty)
        #expect(!bobKey.isEmpty)
        #expect(aliceKey != bobKey)
        #expect(KeychainAutofill.storageAccountKey(origin: "http://example.com", username: "alice") == "")
        #expect(KeychainAutofill.storageAccountKey(origin: "https://example.com", username: "bad\u{1F}user") == "")

        let parsedAlice = KeychainAutofill.parseStorageAccountKey(aliceKey)
        #expect(parsedAlice.origin == "https://example.com")
        #expect(parsedAlice.username == "alice@example.com")

        let parsedLegacy = KeychainAutofill.parseStorageAccountKey("https://example.com")
        #expect(parsedLegacy.origin == "https://example.com")
        #expect(parsedLegacy.username == nil)

        #expect(KeychainAutofill.matchesOrigin(aliceKey, origin: "https://example.com"))
        #expect(KeychainAutofill.matchesOrigin("https://example.com", origin: "https://example.com"))
        #expect(!KeychainAutofill.matchesOrigin(aliceKey, origin: "https://other.example.com"))
    }

    @Test func sitePermissionsReflectMacOSEnforceabilityTruthfully() {
        #expect(SitePermissionKind.camera.isEnforceableInKestrel)
        #expect(SitePermissionKind.microphone.isEnforceableInKestrel)
        #expect(!SitePermissionKind.geolocation.isEnforceableInKestrel)
        #expect(!SitePermissionKind.motion.isEnforceableInKestrel)
        #expect(SitePermissionKind.macOSVisibleCases == [.camera, .microphone, .geolocation])
        #expect(!SitePermissionKind.macOSVisibleCases.contains(.motion))
    }

    @Test @MainActor func secondaryWindowStoreDoesNotPersistPrimaryState() {
        let sharedBM = BookmarksStore(isPrivate: true)
        let sharedHist = HistoryStore(isPrivate: true)
        let store = BrowserStore(
            isPrivate: false,
            isSecondaryWindow: true,
            sharedBookmarksStore: sharedBM,
            sharedHistoryStore: sharedHist,
            compileRuleListsOnInit: false,
            forceEphemeralStores: true
        )
        #expect(store.isSecondaryWindow)
        #expect(store.bookmarksStore === sharedBM)
        #expect(store.historyStore === sharedHist)
        #expect(store.tabs.count == 1)
    }

    @Test func devToolsSensitiveHeaderAndCookieMasking() {
        #expect(DevToolsFormat.isSensitiveHeader("Set-Cookie"))
        #expect(DevToolsFormat.isSensitiveHeader("authorization"))
        #expect(DevToolsFormat.isSensitiveHeader("X-API-Key"))
        #expect(!DevToolsFormat.isSensitiveHeader("Content-Type"))
        #expect(DevToolsFormat.maskSecret("token=abc", revealed: false) == "••••••••")
        #expect(DevToolsFormat.maskSecret("token=abc", revealed: true) == "token=abc")
        #expect(DevToolsFormat.maskSecret("", revealed: false) == "")
    }

    @Test func devToolsCookieDomainMatchingAndFlags() {
        #expect(DevToolsFormat.cookieMatchesHost(cookieDomain: ".example.com", pageHost: "app.example.com"))
        #expect(DevToolsFormat.cookieMatchesHost(cookieDomain: "example.com", pageHost: "example.com"))
        #expect(!DevToolsFormat.cookieMatchesHost(cookieDomain: "example.com", pageHost: "notexample.com"))
        let ck = DevToolsCookieEntry(
            name: "sid", value: "xyz", domain: ".example.com", path: "/",
            isSecure: true, isHTTPOnly: true, isSessionOnly: true, sameSite: "Lax", expiresAt: nil
        )
        #expect(ck.flagsSummary == "Secure · HttpOnly · SameSite=Lax · Session")
    }

    @Test func keychainSavePromptPolicyEnforcesSecurityGates() {
        let existing = KeychainAutofill.Credential(username: "alice", password: "secret")
        #expect(!KeychainAutofill.shouldOfferSavePrompt(origin: "https://example.com", username: "alice", password: "secret", isPrivate: false, isAgentOwned: false, existing: existing))
        #expect(KeychainAutofill.shouldOfferSavePrompt(origin: "https://example.com", username: "alice", password: "new-password", isPrivate: false, isAgentOwned: false, existing: existing))
        #expect(!KeychainAutofill.shouldOfferSavePrompt(origin: "https://example.com", username: "alice", password: "new-password", isPrivate: true, isAgentOwned: false, existing: nil))
        #expect(!KeychainAutofill.shouldOfferSavePrompt(origin: "https://example.com", username: "alice", password: "new-password", isPrivate: false, isAgentOwned: true, existing: nil))
        #expect(!KeychainAutofill.shouldOfferSavePrompt(origin: "http://example.com", username: "alice", password: "pw", isPrivate: false, isAgentOwned: false, existing: nil))
    }
}
