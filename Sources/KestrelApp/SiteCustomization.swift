import Foundation

/// Per-host page customization settings persisted in `state.json` (bounded LRU).
/// Applied strictly inside the isolated `kestrel-shield` `WKContentWorld`.
struct SiteCustomization: Codable, Equatable, Sendable {
    var forceDark: Bool = false
    var killSticky: Bool = false
    var unlockCopyPaste: Bool = false
    var blockWebfonts: Bool = false
    var blockJS: Bool = false

    var isDefault: Bool {
        !forceDark && !killSticky && !unlockCopyPaste && !blockWebfonts && !blockJS
    }

    nonisolated func generatedCSS() -> String {
        var rules: [String] = []
        if forceDark {
            rules.append("""
            html { filter: invert(0.92) hue-rotate(180deg) !important; background: #111 !important; }
            img, video, picture, canvas, svg, [style*="background-image"] { filter: invert(1) hue-rotate(180deg) !important; }
            """)
        }
        if killSticky {
            rules.append("""
            header, nav, [style*="position: fixed"], [style*="position:fixed"], [style*="position: sticky"], [style*="position:sticky"] {
              position: static !important;
            }
            """)
        }
        if unlockCopyPaste {
            rules.append("""
            *, *::before, *::after {
              -webkit-user-select: text !important;
              user-select: text !important;
            }
            """)
        }
        if blockWebfonts {
            rules.append("""
            @font-face { src: local("system-ui") !important; }
            body, input, button, select, textarea { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif !important; }
            """)
        }
        return rules.joined(separator: "\n")
    }

    nonisolated func generatedScriptJS() -> String {
        var chunks: [String] = []
        let css = generatedCSS()
        if !css.isEmpty {
            let escapedCSS = (try? JSONEncoder().encode(css)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
            chunks.append("""
            (() => {
              const id = '__kestrel_site_custom_css';
              let el = document.getElementById(id);
              if (!el) {
                el = document.createElement('style');
                el.id = id;
                (document.head || document.documentElement).appendChild(el);
              }
              el.textContent = \(escapedCSS);
            })();
            """)
        }
        if killSticky {
            chunks.append("""
            (() => {
              const unstick = () => {
                document.querySelectorAll('header, nav, div, section, aside').forEach((el) => {
                  const cs = getComputedStyle(el);
                  if ((cs.position === 'fixed' || cs.position === 'sticky') && el.offsetHeight > 0 && el.offsetHeight < 180) {
                    el.style.setProperty('position', 'static', 'important');
                  }
                });
              };
              if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', unstick, { once: true });
              else unstick();
            })();
            """)
        }
        if unlockCopyPaste {
            chunks.append("""
            (() => {
              if (window.__kestrelUnlockCopyApplied) return;
              window.__kestrelUnlockCopyApplied = true;
              const events = ['copy', 'cut', 'paste', 'contextmenu', 'selectstart', 'dragstart'];
              for (const ev of events) {
                document.addEventListener(ev, (e) => { e.stopPropagation(); }, true);
                window.addEventListener(ev, (e) => { e.stopPropagation(); }, true);
              }
              const clearInline = () => {
                ['oncopy','oncut','onpaste','oncontextmenu','onselectstart','ondragstart'].forEach((attr) => {
                  if (document.documentElement) document.documentElement[attr] = null;
                  if (document.body) document.body[attr] = null;
                });
              };
              clearInline();
              document.addEventListener('DOMContentLoaded', clearInline, { once: true });
            })();
            """)
        }
        if blockWebfonts {
            chunks.append("""
            (() => {
              if (document.fonts && typeof document.fonts.add === 'function') {
                document.fonts.add = function() { return this; };
              }
            })();
            """)
        }
        return chunks.joined(separator: "\n")
    }
}
