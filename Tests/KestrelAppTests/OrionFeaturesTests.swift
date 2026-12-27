import Foundation
import Testing
@testable import KestrelApp

@Suite("OrionFeaturesTests")
struct OrionFeaturesTests {
    @Test("WindowChromePolicy returns expected toolbar heights and window levels")
    func windowChromePolicy() {
        #expect(WindowChromePolicy.toolbarHeight(compact: false) == 46)
        #expect(WindowChromePolicy.toolbarHeight(compact: true) == 34)
        #expect(WindowChromePolicy.windowLevel(floating: true) == .floating)
        #expect(WindowChromePolicy.windowLevel(floating: false) == .normal)
    }

    @Test("Wayback URL builder validates public HTTP(S) URLs only")
    func waybackURLValidation() {
        #expect(KestrelWebScripts.waybackURL(for: "https://example.com/gone") == "https://web.archive.org/web/*/https://example.com/gone")
        #expect(KestrelWebScripts.waybackURL(for: "http://example.org/old") == "https://web.archive.org/web/*/http://example.org/old")
        #expect(KestrelWebScripts.waybackURL(for: "kestrel://start") == nil)
        #expect(KestrelWebScripts.waybackURL(for: "file:///etc/passwd") == nil)
        #expect(KestrelWebScripts.waybackURL(for: "javascript:alert(1)") == nil)
        #expect(KestrelWebScripts.waybackURL(for: "http://localhost:8080/test") == nil)
        #expect(KestrelWebScripts.waybackURL(for: "http://127.0.0.1/secret") == nil)
        #expect(KestrelWebScripts.waybackURL(for: "http://printer.local/status") == nil)
    }

    @Test("TreeTabOrganizer computes depth, collapse hiding, cycles, and recursive descendants")
    func treeTabOrganizer() {
        let sp = UUID()
        let p = BrowserTabModel(id: UUID(), spaceID: sp, title: "Parent", urlString: "https://a.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: nil, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let c1 = BrowserTabModel(id: UUID(), spaceID: sp, title: "Child", urlString: "https://b.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: p.id, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let gc = BrowserTabModel(id: UUID(), spaceID: sp, title: "Grandchild", urlString: "https://c.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: c1.id, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let ggc = BrowserTabModel(id: UUID(), spaceID: sp, title: "GreatGrandchild", urlString: "https://d.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: gc.id, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let gggc = BrowserTabModel(id: UUID(), spaceID: sp, title: "Deep", urlString: "https://e.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: ggc.id, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])

        let expanded = TreeTabOrganizer.visibleRows(from: [p, c1, gc, ggc, gggc], collapsedIDs: [])
        #expect(expanded.count == 5)
        #expect(expanded.map(\.depth) == [0, 1, 2, 3, 3])
        #expect(expanded[0].hasChildren == true)
        #expect(expanded[4].hasChildren == false)

        let collapsed = TreeTabOrganizer.visibleRows(from: [p, c1, gc, ggc, gggc], collapsedIDs: [p.id])
        #expect(collapsed.count == 1)
        #expect(collapsed[0].isCollapsed == true)
        #expect(collapsed[0].hiddenDescendantCount == 4)

        let desc = Set(TreeTabOrganizer.descendantIDs(of: p.id, in: [p, c1, gc, ggc, gggc]))
        #expect(desc == [c1.id, gc.id, ggc.id, gggc.id])

        // Cycle safety
        let xID = UUID(), yID = UUID()
        let x = BrowserTabModel(id: xID, spaceID: sp, title: "X", urlString: "https://x.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: yID, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        let y = BrowserTabModel(id: yID, spaceID: sp, title: "Y", urlString: "https://y.com", isPinned: false, isHibernated: false, isLockdown: false, isAgentOwned: false, parentTabID: xID, lastActiveAt: Date(), blockedCount: 0, webMCPTools: [])
        #expect(TreeTabOrganizer.visibleRows(from: [x, y], collapsedIDs: []).count == 2)
        #expect(TreeTabOrganizer.descendantIDs(of: xID, in: [x, y]) == [yID])
    }

    @Test("External link Peek routing respects preference, Shift modifier, and scheme")
    func externalLinkPeekRouting() {
        let https = URL(string: "https://example.com")!
        let http = URL(string: "http://example.com")!
        let internalURL = URL(string: "kestrel://start#bookmarks")!
        #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: false, shiftHeld: false, url: https) == false)
        #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: true, shiftHeld: false, url: https) == true)
        #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: false, shiftHeld: true, url: http) == true)
        #expect(AppDelegate.shouldOpenExternalInPeek(preferenceEnabled: true, shiftHeld: true, url: internalURL) == false)
    }

    @Test("SiteCustomization generates targeted CSS/JS and detects default state")
    func siteCustomizationGeneration() {
        let empty = SiteCustomization()
        #expect(empty.isDefault == true)
        #expect(empty.generatedCSS().isEmpty)
        #expect(empty.generatedScriptJS().isEmpty)

        let custom = SiteCustomization(forceDark: true, killSticky: true, unlockCopyPaste: true, blockWebfonts: true, blockJS: false)
        #expect(custom.isDefault == false)
        let css = custom.generatedCSS()
        #expect(css.contains("invert(0.92)"))
        #expect(css.contains("position: static"))
        #expect(css.contains("user-select: text"))
        #expect(css.contains("@font-face"))
        let js = custom.generatedScriptJS()
        #expect(js.contains("contextmenu"))
        #expect(js.contains("stopPropagation"))
        #expect(js.contains("document.fonts.add"))
    }

    @Test("ReaderModeController escapes untrusted content and enforces strict CSP")
    func readerModeEscapingAndCSP() throws {
        let json = ###"{"title":"Hello <script>alert(1)</script>","byline":"Jane","host":"example.com","blocks":["First paragraph with <b>tags</b>.","## Subhead","> Quote text here."]}"###
        let article = try #require(ReaderModeController.parseArticleJSON(json))
        #expect(article.paragraphs.count == 3)
        #expect(ReaderModeController.estimateReadingTime(wordCount: 450) == 2)
        #expect(ReaderModeController.estimateReadingTime(wordCount: 0) == 1)
        let html = ReaderModeController.renderHTML(article: article, typography: .serif, fontSizePx: 19, dark: false)
        #expect(html.contains("default-src 'none'"))
        #expect(!html.contains("<script>"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        #expect(html.contains("<h2>Subhead</h2>"))
        #expect(html.contains("<blockquote>Quote text here.</blockquote>"))
        #expect(html.contains("font-size: 19px"))
    }

    @Test("ReadingListStore validates URLs, deduplicates, persists, and toggles read state")
    @MainActor
    func readingListCRUD() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-rl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = ReadingListStore(isPrivate: false, storageURL: tmp)
        #expect(store.add(title: "Bad", url: "javascript:alert(1)", excerpt: "") == nil)
        let item = try #require(store.add(title: "Article", url: "https://example.com/post", excerpt: "Summary"))
        #expect(store.add(title: "Dup", url: "https://example.com/post", excerpt: "")?.id == item.id)
        #expect(store.items(unreadOnly: true).count == 1)
        store.toggleRead(id: item.id)
        #expect(store.items(unreadOnly: true).isEmpty)
        store.flush()
        let reloaded = ReadingListStore(isPrivate: false, storageURL: tmp)
        #expect(reloaded.items(unreadOnly: false).count == 1)
        #expect(reloaded.items(unreadOnly: false).first?.isRead == true)
        store.remove(id: item.id)
        #expect(store.items(unreadOnly: false).isEmpty)
    }

    @Test("PowerMonitor tightens tab hibernation on battery or Low Power Mode")
    func powerMonitorEffectiveInterval() {
        #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .acPower, userForcedLowPower: false) == 15)
        #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .onBattery, userForcedLowPower: false) == 5)
        #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .systemLowPower, userForcedLowPower: false) == 3)
        #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 2, state: .onBattery, userForcedLowPower: false) == 2)
        #expect(PowerMonitor.effectiveHibernationMinutes(baseMinutes: 15, state: .acPower, userForcedLowPower: true) == 3)
    }

    @Test("TabSwitcherState wraps forward and backward cleanly")
    func tabSwitcherWraparound() {
        let a = UUID(), b = UUID(), c = UUID()
        var state = TabSwitcherState(orderedTabIDs: [a, b, c], selectedIndex: 0)
        state.step(delta: 1)
        #expect(state.selectedTabID == b)
        state.step(delta: -2)
        #expect(state.selectedTabID == c)
        state.step(delta: 1)
        #expect(state.selectedTabID == a)
    }

    @Test("SpaceModel decodes legacy JSON without badgeEmoji")
    func spaceModelLegacyDecode() throws {
        let json = #"{"id":"11111111-1111-4111-8111-111111111111","name":"Personal","dataStoreID":"11111111-1111-4111-8111-111111111111","policy":"readonly","isEphemeral":false,"shieldEnabled":true}"#
        let decoded = try JSONDecoder().decode(SpaceModel.self, from: Data(json.utf8))
        #expect(decoded.name == "Personal")
        #expect(decoded.badgeEmoji == nil)
    }

    @Test("moveTab reassigns space and clears cross-space parentTabID")
    @MainActor
    func moveTabCrossSpace() {
        let store = BrowserStore(isPrivate: true)
        store.createSpace(name: "Secondary", ephemeral: true, policy: .readonly)
        guard store.spaces.count >= 2 else { return }
        let targetSpace = store.spaces[1].id
        let parent = store.openTab(urlString: "https://parent.example", spaceID: store.spaces[0].id)
        let child = store.openTab(urlString: "https://child.example", spaceID: store.spaces[0].id, parentID: parent.id)
        store.moveTab(id: child.id, toSpace: targetSpace)
        let moved = store.tabs.first { $0.id == child.id }
        #expect(moved?.spaceID == targetSpace)
        #expect(moved?.parentTabID == nil)
    }

    @Test("KestrelUserAgent parses valid Safari versions and rejects malformed values")
    func kestrelUserAgentParsing() {
        #expect(KestrelUserAgent.parseSafariVersion(from: ["CFBundleShortVersionString": "26.2"]) == "26.2")
        #expect(KestrelUserAgent.parseSafariVersion(from: ["CFBundleShortVersionString": " 18.5.1 "]) == "18.5.1")
        #expect(KestrelUserAgent.parseSafariVersion(from: nil) == KestrelUserAgent.fallbackSafariVersion)
        #expect(KestrelUserAgent.parseSafariVersion(from: [:]) == KestrelUserAgent.fallbackSafariVersion)
        #expect(KestrelUserAgent.parseSafariVersion(from: ["CFBundleShortVersionString": ""]) == KestrelUserAgent.fallbackSafariVersion)
        #expect(KestrelUserAgent.parseSafariVersion(from: ["CFBundleShortVersionString": "26.2\r\nX-Injected: 1"]) == KestrelUserAgent.fallbackSafariVersion)
        #expect(KestrelUserAgent.parseSafariVersion(from: ["CFBundleShortVersionString": "..1"]) == KestrelUserAgent.fallbackSafariVersion)
        #expect(KestrelUserAgent.applicationNameForUserAgent.hasPrefix("Version/"))
        #expect(KestrelUserAgent.applicationNameForUserAgent.hasSuffix(" Safari/605.1.15"))
    }
}
