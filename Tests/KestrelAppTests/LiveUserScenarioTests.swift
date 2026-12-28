import AppKit
import Foundation
import Testing
import WebKit
@testable import KestrelApp

@Suite("Live User Scenario QA Probes", .serialized)
@MainActor
struct LiveUserScenarioTests {
    private static let fixtureHTML = """
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><title>Kestrel QA Fixture</title></head>
    <body>
    <script>
      window.__kestrelRunAutoProbes = async () => {
        const data = {
          isSecureContext: window.isSecureContext,
          geolocationAPI: !!navigator.geolocation,
          mediaDevicesAPI: !!navigator.mediaDevices,
          getUserMediaAPI: typeof navigator.mediaDevices?.getUserMedia === 'function',
          getDisplayMediaAPI: typeof navigator.mediaDevices?.getDisplayMedia === 'function',
          enumerateDevicesAPI: typeof navigator.mediaDevices?.enumerateDevices === 'function',
          notificationAPI: typeof Notification !== 'undefined',
          clipboardAPI: !!navigator.clipboard,
          fullscreenEnabled: !!document.fullscreenEnabled,
          rtcPeerConnection: typeof RTCPeerConnection === 'function',
          webMCP: typeof document.modelContext === 'object' && !!document.modelContext,
          permissionsAPI: typeof navigator.permissions?.query === 'function'
        };
        if (navigator.permissions?.query) {
          data.permissionsStates = {};
          for (const name of ['geolocation', 'camera', 'microphone', 'notifications']) {
            try {
              data.permissionsStates[name] = (await navigator.permissions.query({ name })).state;
            } catch (e) {
              data.permissionsStates[name] = 'unsupported:' + e.name;
            }
          }
        }
        return data;
      };
    </script>
    </body></html>
    """

    private func startLoopbackServer() throws -> (Process, Int, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-qa-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.fixtureHTML.write(to: dir.appendingPathComponent("user-scenarios.html"), atomically: true, encoding: .utf8)

        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", """
import http.server, socketserver
class Q(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw): super().__init__(*a, directory=\(String(reflecting: dir.path)), **kw)
    def log_message(self, *a): pass
with socketserver.TCPServer(("127.0.0.1", 0), Q) as httpd:
    print(httpd.server_address[1], flush=True)
    httpd.serve_forever()
"""]
        let pipe = Pipe()
        server.standardOutput = pipe
        try server.run()
        let portData = pipe.fileHandleForReading.availableData
        let portStr = String(data: portData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let port = try #require(Int(portStr), "Expected ephemeral port, got '\(portStr)'")
        return (server, port, dir)
    }

    private func evalAsyncJSON(_ webView: WKWebView, _ body: String) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let val):
                    cont.resume(returning: (val as? String) ?? String(describing: val))
                case .failure(let err):
                    cont.resume(throwing: err)
                }
            }
        }
    }

    @Test func liveWebKitAPIAndPermissionsMatrix() async throws {
        let (server, port, dir) = try startLoopbackServer()
        defer {
            server.terminate()
            try? FileManager.default.removeItem(at: dir)
        }

        let url = "http://127.0.0.1:\(port)/user-scenarios.html"
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        let tab = store.openTab(urlString: url, agentOwned: false)
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }

        host.load(urlString: url)
        let loaded = await host.awaitLoadCompletion(timeoutSeconds: 10)
        #expect(loaded, "Expected local QA fixture to finish loading")

        let probeJSON = try await evalAsyncJSON(host.webView, "return await window.__kestrelRunAutoProbes().then(d => JSON.stringify(d));")
        let data = try #require(probeJSON.data(using: String.Encoding.utf8))
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["isSecureContext"] as? Bool == true)
        #expect(obj["geolocationAPI"] as? Bool == true)
        #expect(obj["mediaDevicesAPI"] as? Bool == true)
        #expect(obj["getUserMediaAPI"] as? Bool == true)
        #expect(obj["getDisplayMediaAPI"] as? Bool == true)
        #expect(obj["clipboardAPI"] as? Bool == true)
        #expect(obj["fullscreenEnabled"] as? Bool == true)
        #expect(obj["webMCP"] as? Bool == true)

        // Check insecure non-loopback HTTP context gates mediaDevices & clipboard
        let insecureHost = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { insecureHost.teardown() }
        insecureHost.webView.loadHTMLString("<!doctype html><html><body>insecure</body></html>", baseURL: URL(string: "http://example.invalid/"))
        try await Task.sleep(nanoseconds: 500_000_000)
        let insecureJSON = (try await insecureHost.webView.evaluateJavaScript("""
        JSON.stringify({
          isSecureContext: window.isSecureContext,
          mediaDevicesAPI: !!navigator.mediaDevices,
          clipboardAPI: !!navigator.clipboard
        })
        """)) as? String ?? "{}"
        let insecureObj = try #require(JSONSerialization.jsonObject(with: Data(insecureJSON.utf8)) as? [String: Any])
        #expect(insecureObj["isSecureContext"] as? Bool == false)
        #expect(insecureObj["mediaDevicesAPI"] as? Bool == false)
        #expect(insecureObj["clipboardAPI"] as? Bool == false)
    }

    @Test func originScopedPermissionsAndPeekDelegates() throws {
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }

        // Origin-scoped permissions must NEVER leak across schemes or ports
        store.setSitePermission(.allow, forOrigin: "http://127.0.0.1:54639", kind: .camera)
        #expect(store.sitePermission(forOrigin: "http://127.0.0.1:54639", kind: .camera) == .allow)
        #expect(store.sitePermission(forOrigin: "https://127.0.0.1:54639", kind: .camera) == nil)
        #expect(store.sitePermission(forOrigin: "http://127.0.0.1:9999", kind: .camera) == nil)
        #expect(store.sitePermission(forOrigin: "https://127.0.0.1:9999", kind: .camera) == nil)

        // Default ports normalize cleanly
        store.setSitePermission(.deny, forOrigin: "https://example.com:443", kind: .microphone)
        #expect(store.sitePermission(forOrigin: "https://example.com", kind: .microphone) == .deny)
        #expect(store.sitePermission(forOrigin: "http://example.com", kind: .microphone) == nil)

        // Legacy bare-host permission never leaks into an explicit origin lookup
        store.setSitePermission(.allow, forHost: "legacy.example", kind: .camera)
        #expect(store.sitePermission(forOrigin: "https://legacy.example", kind: .camera) == nil)
        // Resetting the origin cleans up legacy bare-host entries for that host too
        store.resetSitePermissions(forOrigin: "https://legacy.example")
        #expect(store.sitePermission(forHost: "legacy.example", kind: .camera) == nil)

        // PeekOverlayController must implement all WKUIDelegate safety/UX hooks
        let peekSelMedia = #selector(WKUIDelegate.webView(_:requestMediaCapturePermissionFor:initiatedByFrame:type:decisionHandler:))
        let peekSelOpen = #selector(WKUIDelegate.webView(_:runOpenPanelWith:initiatedByFrame:completionHandler:))
        let peekSelAlert = #selector(WKUIDelegate.webView(_:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:))
        let peekSelConfirm = #selector(WKUIDelegate.webView(_:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:))
        let peekSelPrompt = #selector(WKUIDelegate.webView(_:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:))
        #expect(PeekOverlayController.instancesRespond(to: peekSelMedia))
        #expect(PeekOverlayController.instancesRespond(to: peekSelOpen))
        #expect(PeekOverlayController.instancesRespond(to: peekSelAlert))
        #expect(PeekOverlayController.instancesRespond(to: peekSelConfirm))
        #expect(PeekOverlayController.instancesRespond(to: peekSelPrompt))
        #expect(TabWebViewHost.instancesRespond(to: peekSelAlert))
    }

    @Test func liveSelfSignedTLSCertIsRejectedAndShowsInterstitial() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-tls-qa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let certPath = tmpDir.appendingPathComponent("cert.pem").path
        let keyPath = tmpDir.appendingPathComponent("key.pem").path

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        gen.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-keyout", keyPath, "-out", certPath, "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1"]
        gen.standardOutput = Pipe()
        gen.standardError = Pipe()
        try gen.run()
        gen.waitUntilExit()
        #expect(gen.terminationStatus == 0)

        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", """
import http.server, ssl, socketserver
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type","text/html"); self.end_headers()
        self.wfile.write(b"<h1>SHOULD_NOT_LOAD</h1>")
    def log_message(self, *a): pass
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(certfile=\(String(reflecting: certPath)), keyfile=\(String(reflecting: keyPath)))
with socketserver.TCPServer(("127.0.0.1", 0), H) as httpd:
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    print(httpd.server_address[1], flush=True)
    httpd.serve_forever()
"""]
        let pipe = Pipe()
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate() }

        let portStr = String(data: pipe.fileHandleForReading.availableData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let port = try #require(Int(portStr))
        let url = "https://127.0.0.1:\(port)/"

        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        let tab = store.openTab(urlString: url)
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }

        host.load(urlString: url)
        let loaded = await host.awaitLoadCompletion(timeoutSeconds: 8)
        try await Task.sleep(nanoseconds: 500_000_000)
        let bodyText = (try? await host.webView.evaluateJavaScript("document.body.innerText")) as? String ?? ""
        let rejectedEvent = store.agentEvents.contains { $0.actor == "tls" && $0.action == "reject_cert" }
        #expect(!loaded)
        #expect(!bodyText.contains("SHOULD_NOT_LOAD"))
        #expect(rejectedEvent)
    }

    @Test func liveLockdownAndExternalSchemeGuards() throws {
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        var tab = store.openTab(urlString: "about:blank")
        tab.isLockdown = true
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }
        #expect(host.webView.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)

        // External origins must never open kestrel://, javascript:, or file:// popups
        #expect(host.resolvePopupTargetURL(url: URL(string: "kestrel://start"), sourceURL: URL(string: "https://evil.example/")) == nil)
        #expect(host.resolvePopupTargetURL(url: URL(string: "javascript:alert(1)"), sourceURL: URL(string: "https://evil.example/")) == nil)
        #expect(host.resolvePopupTargetURL(url: URL(string: "file:///etc/passwd"), sourceURL: URL(string: "https://evil.example/")) == nil)
        // Same-scheme file:// popup stays allowed for local human docs
        #expect(host.resolvePopupTargetURL(url: URL(string: "file:///tmp/b.html"), sourceURL: URL(string: "file:///tmp/a.html")) == "file:///tmp/b.html")
    }

    @Test func liveKestrelSchemeWebMCPDemo() async throws {
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        let tab = store.openTab(urlString: "kestrel://webmcp-demo")
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }
        host.load(urlString: "kestrel://webmcp-demo")
        let ok = await host.awaitLoadCompletion(timeoutSeconds: 8)
        let hasModelContext = try? await host.webView.evaluateJavaScript("typeof document.modelContext === 'object'") as? Bool
        #expect(ok)
        #expect(hasModelContext == true)
    }

    @Test func livePasskeyCapabilityShimReportsHonestCapabilitiesAndNotifies() async throws {
        #expect(!KestrelPasskeySupport.hasBrowserPasskeyEntitlement)
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        let tab = store.openTab(urlString: "https://accounts.google.com/", agentOwned: false)
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }

        let html = "<!doctype html><html><body>passkey-shim-test</body></html>"
        host.webView.loadHTMLString(html, baseURL: URL(string: "https://accounts.google.com/"))
        try await Task.sleep(nanoseconds: 500_000_000)

        let jsonStr = try await evalAsyncJSON(host.webView, """
            const caps = (typeof PublicKeyCredential === 'function' && PublicKeyCredential.getClientCapabilities)
                ? await PublicKeyCredential.getClientCapabilities()
                : null;
            let getError = '';
            try {
                await navigator.credentials.get({
                    publicKey: { challenge: new Uint8Array(16), rpId: 'accounts.google.com', timeout: 2000 }
                });
            } catch (e) {
                getError = e?.name || 'Error';
            }
            return JSON.stringify({
                shimInstalled: !!window.__kestrelPasskeyShim,
                caps,
                getError
            });
        """)
        let data = try #require(jsonStr.data(using: .utf8))
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["shimInstalled"] as? Bool == true)
        let caps = try #require(obj["caps"] as? [String: Any])
        #expect(caps["passkeyPlatformAuthenticator"] as? Bool == false)
        #expect(caps["userVerifyingPlatformAuthenticator"] as? Bool == false)
        #expect(caps["conditionalGet"] as? Bool == false)
        #expect(obj["getError"] as? String == "NotAllowedError")

        try await Task.sleep(nanoseconds: 250_000_000)
        let event = store.agentEvents.first { $0.actor == "auth" && $0.action == "passkey_unavailable" }
        #expect(event != nil)
        #expect(event?.target == "https://accounts.google.com")
    }
}
