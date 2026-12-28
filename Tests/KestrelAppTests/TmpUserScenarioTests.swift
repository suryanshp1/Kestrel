import AppKit
import Foundation
import Testing
import WebKit
@testable import KestrelApp

@Suite("Live User Scenario QA Probes", .serialized)
@MainActor
struct TmpUserScenarioTests {
    private func startLoopbackServer(directory: String) throws -> (Process, Int) {
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", """
import http.server, socketserver
class Q(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw): super().__init__(*a, directory=\(String(reflecting: directory)), **kw)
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
        return (server, port)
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
        let htmlPath = "/Users/surajpandey/.gemini/antigravity/brain/1bd11fc2-e802-436f-b5d2-84874c1cc6df/scratch/user-scenarios.html"
        let scratchDir = URL(fileURLWithPath: htmlPath).deletingLastPathComponent().path
        let (server, port) = try startLoopbackServer(directory: scratchDir)
        defer { server.terminate() }

        let url = "http://127.0.0.1:\(port)/user-scenarios.html"
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        let tab = store.openTab(urlString: url, agentOwned: false)
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }

        host.load(urlString: url)
        let loaded = await host.awaitLoadCompletion(timeoutSeconds: 10)
        #expect(loaded, "Expected local QA page to finish loading")

        let probeJSON = try await evalAsyncJSON(host.webView, "return await window.__kestrelRunAutoProbes().then(d => JSON.stringify(d));")
        print("LIVE_WEBKIT_PROBES=\(probeJSON)")

        let data = try #require(probeJSON.data(using: String.Encoding.utf8))
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["isSecureContext"] as? Bool == true)
        #expect(obj["geolocationAPI"] as? Bool == true)
        #expect(obj["mediaDevicesAPI"] as? Bool == true)
        #expect(obj["getUserMediaAPI"] as? Bool == true)
        #expect(obj["clipboardAPI"] as? Bool == true)
        #expect(obj["fullscreenEnabled"] as? Bool == true)
        #expect(obj["webMCP"] as? Bool == true)

        // Check geolocation & media on insecure non-loopback HTTP context
        let insecureHost = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { insecureHost.teardown() }
        insecureHost.webView.loadHTMLString("<!doctype html><html><body>insecure</body></html>", baseURL: URL(string: "http://example.invalid/"))
        try await Task.sleep(nanoseconds: 600_000_000)
        let insecureProbe = try await insecureHost.webView.evaluateJavaScript("""
        JSON.stringify({
          isSecureContext: window.isSecureContext,
          geolocationAPI: !!navigator.geolocation,
          mediaDevicesAPI: !!navigator.mediaDevices,
          getUserMediaAPI: typeof navigator.mediaDevices?.getUserMedia === 'function',
          clipboardAPI: !!navigator.clipboard,
          notificationAPI: typeof Notification !== 'undefined',
          webMCP: !!document.modelContext
        })
        """) as? String ?? "{}"
        print("INSECURE_HTTP_PROBES=\(insecureProbe)")
    }

    @Test func liveMediaPermissionDelegateViaRealGetUserMedia() async throws {
        let htmlPath = "/Users/surajpandey/.gemini/antigravity/brain/1bd11fc2-e802-436f-b5d2-84874c1cc6df/scratch/user-scenarios.html"
        let scratchDir = URL(fileURLWithPath: htmlPath).deletingLastPathComponent().path
        let (server, port) = try startLoopbackServer(directory: scratchDir)
        defer { server.terminate() }
        let url = "http://127.0.0.1:\(port)/user-scenarios.html"

        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }

        // 1. Agent-owned tab calling real getUserMedia (video, audio, both) MUST be denied & audited
        let agentTab = store.openTab(urlString: url, agentOwned: true)
        let agentHost = TabWebViewHost(tab: agentTab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { agentHost.teardown() }
        agentHost.load(urlString: url)
        let agentLoaded = await agentHost.awaitLoadCompletion(timeoutSeconds: 10)
        #expect(agentLoaded)

        let agentMediaRes = try await evalAsyncJSON(agentHost.webView, """
        const attempt = async (c) => {
          try {
            const s = await navigator.mediaDevices.getUserMedia(c);
            s.getTracks().forEach(t => t.stop());
            return 'GRANTED';
          } catch (e) {
            return e.name + ':' + e.message;
          }
        };
        return JSON.stringify({
          cam: await attempt({ video: true, audio: false }),
          mic: await attempt({ video: false, audio: true }),
          both: await attempt({ video: true, audio: true })
        });
        """)
        print("AGENT_REAL_GETUSERMEDIA=\(agentMediaRes)")
        let hasMediaAudit = store.agentEvents.contains { $0.action == "media_capture_blocked" && $0.owaspID == "ASI05" }
        print("AGENT_MEDIA_AUDIT_LOGGED=\(hasMediaAudit), eventCount=\(store.agentEvents.filter { $0.action == "media_capture_blocked" }.count)")

        // 2. Human windowless tab calling real getUserMedia with NO saved permission -> denied safely
        let humanTab = store.openTab(urlString: url, agentOwned: false)
        let humanHost = TabWebViewHost(tab: humanTab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { humanHost.teardown() }
        humanHost.load(urlString: url)
        _ = await humanHost.awaitLoadCompletion(timeoutSeconds: 10)

        let humanNoWinRes = try await evalAsyncJSON(humanHost.webView, """
        try {
          const s = await navigator.mediaDevices.getUserMedia({ video: true });
          s.getTracks().forEach(t => t.stop());
          return 'GRANTED';
        } catch (e) {
          return e.name + ':' + e.message;
        }
        """)
        print("HUMAN_WINDOWLESS_GETUSERMEDIA=\(humanNoWinRes)")

        // 3. Human tab calling navigator.geolocation on agent-owned tab (verify no block hook)
        let agentGeoStatus = try await evalAsyncJSON(agentHost.webView, """
        try {
          const p = await navigator.permissions.query({ name: 'geolocation' });
          return 'perm:' + p.state;
        } catch (e) {
          return 'err:' + e.name + ':' + e.message;
        }
        """)
        print("AGENT_GEO_PERMISSION_QUERY=\(agentGeoStatus)")

        // 4. Confirm host-only permission scoping (different port / scheme share key)
        store.setSitePermission(.allow, forHost: "127.0.0.1", kind: .camera)
        let sameHostOtherPort = store.sitePermission(forHost: URL(string: "https://127.0.0.1:9999")?.host, kind: .camera)
        print("HOST_ONLY_COLLISION=https://127.0.0.1:9999 sees \(String(describing: sameHostOtherPort)) from http://127.0.0.1:\(port)")
        #expect(sameHostOtherPort == .allow)

        // 5. Confirm PeekOverlayController delegate gaps & TabWebViewHost geolocation absence
        let peekSelMedia = #selector(WKUIDelegate.webView(_:requestMediaCapturePermissionFor:initiatedByFrame:type:decisionHandler:))
        let peekSelOpen = #selector(WKUIDelegate.webView(_:runOpenPanelWith:initiatedByFrame:completionHandler:))
        let peekSelAlert = #selector(WKUIDelegate.webView(_:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:))
        let peekSelConfirm = #selector(WKUIDelegate.webView(_:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:))
        let peekSelPrompt = #selector(WKUIDelegate.webView(_:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:))
        let tabRespondsGeo = TabWebViewHost.instancesRespond(to: NSSelectorFromString("webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:"))
        print("DELEGATE_GAPS=peekMedia:\(PeekOverlayController.instancesRespond(to: peekSelMedia)),peekOpen:\(PeekOverlayController.instancesRespond(to: peekSelOpen)),peekAlert:\(PeekOverlayController.instancesRespond(to: peekSelAlert)),peekConfirm:\(PeekOverlayController.instancesRespond(to: peekSelConfirm)),peekPrompt:\(PeekOverlayController.instancesRespond(to: peekSelPrompt)),tabGeo:\(tabRespondsGeo)")

        // 6. Test Notification.requestPermission and Clipboard in WebKit
        let notifClipRes = try await evalAsyncJSON(humanHost.webView, """
        let notif = 'unavailable';
        if (typeof Notification !== 'undefined') {
          try { notif = await Notification.requestPermission(); } catch (e) { notif = 'err:' + e.name; }
        }
        let clipW = 'unavailable', clipR = 'unavailable';
        if (navigator.clipboard) {
          try { await navigator.clipboard.writeText('qa-test'); clipW = 'ok'; } catch (e) { clipW = 'err:' + e.name + ':' + e.message; }
          try { const t = await navigator.clipboard.readText(); clipR = 'ok:' + t; } catch (e) { clipR = 'err:' + e.name + ':' + e.message; }
        }
        return JSON.stringify({ notif, clipW, clipR });
        """)
        print("NOTIF_AND_CLIPBOARD=\(notifClipRes)")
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
        let certSummary = host.certificateSummary(forHost: "127.0.0.1")
        let rejectedEvent = store.agentEvents.contains { $0.actor == "tls" && $0.action == "reject_cert" }
        print("TLS_SELF_SIGNED=loaded:\(loaded),rejectedEvent:\(rejectedEvent),certTrusted:\(String(describing: certSummary?.isTrusted)),containsSecret:\(bodyText.contains("SHOULD_NOT_LOAD")),titleSnippet:\(bodyText.prefix(80).replacingOccurrences(of: "\n", with: " "))")
        #expect(!loaded)
        #expect(!bodyText.contains("SHOULD_NOT_LOAD"))
        #expect(rejectedEvent)
    }

    @Test func liveLockdownAndExternalKestrelSchemeGuard() async throws {
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        var tab = store.openTab(urlString: "about:blank")
        tab.isLockdown = true
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }
        #expect(host.webView.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)

        // Verify resolvePopupTargetURL blocks external page opening kestrel://start
        let blockedInternal = host.resolvePopupTargetURL(
            url: URL(string: "kestrel://start"),
            sourceURL: URL(string: "https://evil.example/")
        )
        let blockedJS = host.resolvePopupTargetURL(
            url: URL(string: "javascript:alert(1)"),
            sourceURL: URL(string: "https://evil.example/")
        )
        let blockedFile = host.resolvePopupTargetURL(
            url: URL(string: "file:///etc/passwd"),
            sourceURL: URL(string: "https://evil.example/")
        )
        print("POPUP_GUARDS=kestrel:\(String(describing: blockedInternal)),js:\(String(describing: blockedJS)),file:\(String(describing: blockedFile))")
        #expect(blockedInternal == nil)
        #expect(blockedJS == nil)
        #expect(blockedFile == nil)
    }

    @Test func liveKestrelSchemeWebMCPDemo() async throws {
        let store = BrowserStore(isPrivate: true)
        defer { store.shutdown() }
        let tab = store.openTab(urlString: "kestrel://webmcp-demo")
        let host = TabWebViewHost(tab: tab, space: store.activeSpace, store: store, actionHandler: nil)
        defer { host.teardown() }
        host.load(urlString: "kestrel://webmcp-demo")
        let ok = await host.awaitLoadCompletion(timeoutSeconds: 8)
        let title = try? await host.webView.evaluateJavaScript("document.title") as? String
        let hasModelContext = try? await host.webView.evaluateJavaScript("typeof document.modelContext === 'object'") as? Bool
        print("WEBMCP_DEMO=ok:\(ok),title:\(title ?? ""),hasModelContext:\(String(describing: hasModelContext))")
        #expect(ok)
        #expect(hasModelContext == true)
    }
}
