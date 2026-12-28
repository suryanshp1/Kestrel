import Foundation
import Security

/// Runtime check for Apple's restricted `com.apple.developer.web-browser.public-key-credential`
/// entitlement, which macOS requires for WKWebView passkey/WebAuthn ceremonies on arbitrary domains.
enum KestrelPasskeySupport {
    static let entitlementKey = "com.apple.developer.web-browser.public-key-credential"

    nonisolated static var hasBrowserPasskeyEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let raw = SecTaskCopyValueForEntitlement(task, entitlementKey as CFString, nil) else {
            return false
        }
        return (raw as? Bool) == true
    }
}

/// Injected scripts running inside isolated WKContentWorld where possible.
enum KestrelWebScripts {
    /// W3C WebMCP imperative client runtime (document.modelContext.registerTool).
    /// Deliberately skips deprecated declarative HTML form attributes (W3C PR #338).
    /// Enforces immutable registration per origin, inputSchema required-key validation,
    /// readOnlyHint metadata, and catalogEpoch deltas to prevent shadow-registry poisoning.
    static let webMCPBridgeJS = #"""
    (() => {
      'use strict';
      if (window.document && window.document.modelContext) return;
      const registry = new Map();
      let catalogEpoch = 0;

      function fnv1aHex(str) {
        let h = 0x811c9dc5;
        for (let i = 0; i < str.length; i++) {
          h ^= str.charCodeAt(i);
          h = Math.imul(h, 0x01000193);
        }
        return (h >>> 0).toString(16).padStart(8, '0');
      }

      function registerTool(def) {
        if (!def || typeof def.name !== 'string' || typeof def.execute !== 'function') {
          throw new TypeError('WebMCP registerTool requires { name, inputSchema, execute }');
        }
        if (window.top !== window.self) {
          // Require allow="tools" on same-origin iframes (ASI04).
          const frameEl = window.frameElement;
          const allow = frameEl ? (frameEl.getAttribute('allow') || '') : '';
          if (!/\btools\b/.test(allow)) {
            throw new DOMException('WebMCP disabled in iframe without allow="tools"', 'SecurityError');
          }
        }
        if (registry.has(def.name)) {
          throw new DOMException('WebMCP tool already registered: ' + def.name, 'InvalidModificationError');
        }
        const inputSchema = def.inputSchema || { type: 'object' };
        const readOnlyHint = Boolean(def.annotations && def.annotations.readOnlyHint);
        let schemaHash = '00000000';
        try {
          schemaHash = fnv1aHex(JSON.stringify(inputSchema));
        } catch (_) {}
        registry.set(def.name, {
          name: def.name,
          description: String(def.description || ''),
          inputSchema,
          outputSchema: def.outputSchema || null,
          readOnlyHint,
          schemaHash,
          origin: location.origin,
          execute: def.execute
        });
        catalogEpoch += 1;
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kestrelWebMCP) {
          window.webkit.messageHandlers.kestrelWebMCP.postMessage({
            type: 'register',
            catalogEpoch,
            tool: {
              name: def.name,
              description: String(def.description || ''),
              origin: location.origin,
              readOnlyHint,
              schemaHash
            }
          });
        }
      }

      function listTools() {
        return Array.from(registry.values()).map(({ name, description, inputSchema, outputSchema, readOnlyHint, schemaHash, origin }) => ({
          name, description, inputSchema, outputSchema, readOnlyHint, schemaHash, origin
        }));
      }

      function getCatalogEpoch() {
        return catalogEpoch;
      }

      async function invokeTool(name, input) {
        const entry = registry.get(name);
        if (!entry) throw new Error('WebMCP tool not found: ' + name);
        const args = (input && typeof input === 'object') ? input : {};
        if (entry.inputSchema && entry.inputSchema.type === 'object') {
          const reqKeys = Array.isArray(entry.inputSchema.required) ? entry.inputSchema.required : [];
          for (const k of reqKeys) {
            if (!(k in args) || args[k] === undefined) {
              throw new TypeError('WebMCP inputSchema missing required key: ' + k);
            }
          }
        }
        const result = await entry.execute(args);
        if (entry.outputSchema && entry.outputSchema.type === 'object' && result && typeof result === 'object') {
          const reqKeys = Array.isArray(entry.outputSchema.required) ? entry.outputSchema.required : [];
          for (const k of reqKeys) {
            if (!(k in result)) {
              throw new TypeError('WebMCP outputSchema missing required key: ' + k);
            }
          }
        }
        return result;
      }

      const api = Object.freeze({ registerTool, listTools, invokeTool, getCatalogEpoch });
      try {
        Object.defineProperty(document, 'modelContext', { value: api, writable: false, configurable: false });
      } catch (_) {}
    })();
    """#

    /// Ad-stripped semantic Accessibility Tree serializer with integer `@eN` refs (~120 tokens/step).
    static var axSnapshotJS: String { axSnapshotJS() }

    static func axSnapshotJS(
        query: String? = nil,
        viewportOnly: Bool = false,
        offset: Int = 0,
        limit: Int = 64,
        diffFromEpoch: Int? = nil
    ) -> String {
        let queryExpr = query.map(jsonLiteral) ?? "null"
        let vpExpr = viewportOnly ? "true" : "false"
        let safeOffset = max(0, offset)
        let safeLimit = max(1, min(limit, 128))
        let diffExpr = diffFromEpoch.map(String.init) ?? "null"
        return """
        (() => {
          const query = \(queryExpr);
          const viewportOnly = \(vpExpr);
          const offset = \(safeOffset);
          const limit = \(safeLimit);
          const diffFromEpoch = \(diffExpr);
          const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG']);
          const vh = window.innerHeight || document.documentElement.clientHeight || 0;
          const vw = window.innerWidth || document.documentElement.clientWidth || 0;
          const isVisible = (el) => {
            const r = el.getBoundingClientRect();
            if (r.width === 0 || r.height === 0) return false;
            if (viewportOnly && (r.bottom < 0 || r.top > vh || r.right < 0 || r.left > vw)) return false;
            const view = el.ownerDocument?.defaultView || window;
            const cs = view.getComputedStyle(el);
            return cs.visibility !== 'hidden' && cs.display !== 'none' && cs.opacity !== '0';
          };
          const resolveLabel = (el) => {
            const direct = el.getAttribute('aria-label');
            if (direct && direct.trim()) return direct.trim();
            const labelledBy = el.getAttribute('aria-labelledby');
            if (labelledBy) {
              const doc = el.ownerDocument || document;
              const parts = labelledBy.split(/\\s+/).map((id) => doc.getElementById(id)?.innerText || '').join(' ').trim();
              if (parts) return parts;
            }
            if (el.id) {
              const doc = el.ownerDocument || document;
              const lbl = doc.querySelector('label[for="' + CSS.escape(el.id) + '"]');
              if (lbl && lbl.innerText && lbl.innerText.trim()) return lbl.innerText.trim();
            }
            return (el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || el.getAttribute('title') || '').trim();
          };
          const stateTags = (el) => {
            const tags = [];
            if (el.disabled || el.getAttribute('aria-disabled') === 'true') tags.push('disabled');
            if (el.checked || el.getAttribute('aria-checked') === 'true') tags.push('checked');
            if (el.getAttribute('aria-expanded') === 'true') tags.push('expanded');
            if (el.getAttribute('aria-selected') === 'true') tags.push('selected');
            return tags.length ? ' [' + tags.join(',') + ']' : '';
          };
          // Stable WeakMap refs prevent positional renumbering from invalidating diff_from_epoch.
          const refMap = window.__kestrelNodeRefs || (window.__kestrelNodeRefs = new WeakMap());
          let nextRef = Number(window.__kestrelNextRef || 1);
          const getStableRef = (el) => {
            let ref = refMap.get(el);
            if (!ref) {
              ref = '@e' + (nextRef++);
              refMap.set(el, ref);
            }
            if (el.getAttribute('data-kestrel-ref') !== ref) {
              el.setAttribute('data-kestrel-ref', ref);
            }
            return ref;
          };
          const epoch = Number(window.__kestrelSnapshotEpoch || 0) + 1;
          window.__kestrelSnapshotEpoch = epoch;
          const prevMap = (window.__kestrelSnapshotCache && diffFromEpoch !== null)
            ? (window.__kestrelSnapshotCache[diffFromEpoch] || null)
            : null;
          const q = query ? query.toLowerCase() : null;
          const selector = 'a,button,input,select,textarea,[contenteditable="true"],[role="button"],[role="link"],[role="textbox"],[role="combobox"],[role="checkbox"],[role="tab"],[role="menuitem"],[role="option"]';
          const rawNodes = [];
          const seen = new Set();
          const collect = (root, depth) => {
            if (!root || depth > 4 || rawNodes.length >= 1024) return;
            root.querySelectorAll(selector).forEach((el) => {
              if (!seen.has(el)) { seen.add(el); rawNodes.push(el); }
            });
            root.querySelectorAll('*').forEach((el) => {
              if (el.shadowRoot) collect(el.shadowRoot, depth + 1);
              if (el.tagName === 'IFRAME') {
                try { if (el.contentDocument) collect(el.contentDocument, depth + 1); } catch (_) {}
              }
            });
          };
          collect(document, 0);
          const all = [];
          rawNodes.forEach((el) => {
            if (skip.has(el.tagName) || !isVisible(el)) return;
            const label = resolveLabel(el).replace(/\\s+/g, ' ').slice(0, 72);
            if (!label) return;
            if (q && !label.toLowerCase().includes(q)) return;
            all.push({ el, label, role: el.getAttribute('role') || el.tagName.toLowerCase(), states: stateTags(el) });
          });
          const total = all.length;
          const slice = all.slice(offset, offset + limit);
          const items = [];
          const currMap = {};
          slice.forEach((entry) => {
            const ref = getStableRef(entry.el);
            const sig = `${entry.role}|${entry.label}|${entry.states}`;
            currMap[ref] = sig;
            if (prevMap && prevMap[ref] === sig) return;
            items.push(`${ref} ${entry.role} "${entry.label}"${entry.states}`);
          });
          window.__kestrelNextRef = nextRef;
          const removedRefs = prevMap
            ? Object.keys(prevMap).filter((k) => !(k in currMap))
            : [];
          window.__kestrelSnapshotCache = window.__kestrelSnapshotCache || {};
          window.__kestrelSnapshotCache[epoch] = currMap;
          const keys = Object.keys(window.__kestrelSnapshotCache);
          if (keys.length > 5) delete window.__kestrelSnapshotCache[keys[0]];
          const text = (document.body ? document.body.innerText : '').trim().replace(/\\s+/g, ' ').slice(0, 900);
          return JSON.stringify({
            url: location.href,
            title: document.title,
            epoch,
            total_elements: total,
            offset,
            has_more: (offset + limit) < total,
            diff_applied: Boolean(prevMap),
            removed_refs: removedRefs,
            refs: items,
            ax_text: items.join('\\n'),
            excerpt: text,
            token_estimate: Math.max(1, Math.round((items.join('\\n').length + text.slice(0, 400).length) / 4))
          });
        })();
        """
    }

    static func scrollAndWaitJS(direction: String, pixels: Int) -> String {
        let dir = jsonLiteral(direction)
        let px = max(100, min(pixels, 4000))
        return """
        const prevHeight = document.documentElement.scrollHeight;
        const delta = Math.min(\(px), 4000) * (\(dir) === 'up' ? -1 : 1);
        window.scrollBy({ top: delta, behavior: 'instant' });
        // Adaptive MutationObserver settle: exits early when DOM goes quiet instead of blind 450 ms sleep.
        await new Promise((resolve) => {
          let settled = false;
          let quietTimer = null;
          let sawMutation = false;
          const finish = () => {
            if (settled) return;
            settled = true;
            obs.disconnect();
            clearTimeout(hardTimer);
            clearTimeout(quietTimer);
            resolve();
          };
          const obs = new MutationObserver(() => {
            sawMutation = true;
            clearTimeout(quietTimer);
            quietTimer = setTimeout(finish, 120);
          });
          obs.observe(document.documentElement, { childList: true, subtree: true });
          quietTimer = setTimeout(() => { if (!sawMutation) finish(); }, 200);
          const hardTimer = setTimeout(finish, 650);
        });
        return JSON.stringify({
          ok: true,
          scroll_y: Math.round(window.scrollY),
          prev_height: prevHeight,
          new_height: document.documentElement.scrollHeight,
          height_grew: document.documentElement.scrollHeight > prevHeight
        });
        """
    }

    static func waitForSelectorJS(selector: String, timeoutMs: Int) -> String {
        let sel = jsonLiteral(selector)
        let ms = max(200, min(timeoutMs, 10000))
        return """
        const sel = \(sel);
        const start = Date.now();
        try {
          if (document.querySelector(sel)) {
            return JSON.stringify({ ok: true, found: true, elapsed_ms: 0 });
          }
        } catch (e) {
          return JSON.stringify({ ok: false, found: false, reason: 'invalid_selector', error: String(e), elapsed_ms: 0 });
        }
        return await new Promise((resolve) => {
          const done = (found) => {
            obs.disconnect();
            clearTimeout(timer);
            resolve(JSON.stringify({ ok: found, found, elapsed_ms: Date.now() - start }));
          };
          const obs = new MutationObserver(() => {
            if (document.querySelector(sel)) done(true);
          });
          obs.observe(document.documentElement, { childList: true, subtree: true });
          const timer = setTimeout(() => done(false), \(ms));
        });
        """
    }

    /// Interactive Element Zapper toggle (click any element on page to hide it cleanly).
    static let elementZapperJS = #"""
    (() => {
      if (window.__kestrelZapperActive) {
        window.__kestrelZapperCleanup && window.__kestrelZapperCleanup();
        return 'off';
      }
      window.__kestrelZapperActive = true;
      let last = null;
      const onMove = (e) => {
        if (last) last.style.outline = last.dataset.__kOldOutline || '';
        const el = e.target;
        if (el && el !== document.body && el !== document.documentElement) {
          if (el.dataset.__kOldOutline === undefined) el.dataset.__kOldOutline = el.style.outline || '';
          el.style.outline = '2px solid #A63A2B';
          last = el;
        }
      };
      const onClick = (e) => {
        e.preventDefault();
        e.stopPropagation();
        const el = e.target;
        if (el && el !== document.body && el !== document.documentElement) {
          el.style.setProperty('display', 'none', 'important');
          const idPart = el.id ? '#' + el.id : '';
          const cls = (typeof el.className === 'string' ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 2) : []);
          const sel = idPart || (el.tagName.toLowerCase() + (cls.length ? '.' + cls.join('.') : ''));
          if (location.hostname && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kestrel) {
            window.webkit.messageHandlers.kestrel.postMessage({ type: 'zapRule', rule: location.hostname + '##' + sel });
          }
        }
        cleanup();
      };
      const onKey = (e) => {
        if (e.key === 'Escape') cleanup();
      };
      const cleanup = () => {
        if (last) last.style.outline = last.dataset.__kOldOutline || '';
        document.removeEventListener('mousemove', onMove, true);
        document.removeEventListener('click', onClick, true);
        document.removeEventListener('keydown', onKey, true);
        window.__kestrelZapperActive = false;
        window.__kestrelZapperCleanup = null;
      };
      window.__kestrelZapperCleanup = cleanup;
      document.addEventListener('mousemove', onMove, true);
      document.addEventListener('click', onClick, true);
      document.addEventListener('keydown', onKey, true);
      return 'on';
    })();
    """#

    /// Iterative main-content-first DOM-to-Markdown extractor stripping scripts, styles, SVGs,
    /// nav/aside/footer boilerplate, and ARIA noise before hitting the 16 KB char budget.
    /// Avoids recursion so deeply nested SPAs never blow the JS call stack.
    static let extractMarkdownJS = #"""
    (() => {
      const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'CANVAS', 'IFRAME']);
      const boilerplate = new Set(['NAV', 'ASIDE', 'FOOTER']);
      const blocks = new Set(['P', 'DIV', 'SECTION', 'ARTICLE', 'HEADER', 'FOOTER', 'MAIN', 'UL', 'OL', 'LI', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'BLOCKQUOTE', 'PRE', 'TR', 'TABLE']);
      let root = document.querySelector('article') || document.querySelector('main');
      if (!root && document.body) {
        let best = document.body;
        let bestScore = 0;
        document.querySelectorAll('section, div, main, article').forEach((el) => {
          if (skip.has(el.tagName) || boilerplate.has(el.tagName)) return;
          const pCount = el.querySelectorAll(':scope > p').length;
          const textLen = (el.innerText || '').length;
          const score = pCount * 120 + Math.min(textLen, 4000) * 0.2;
          if (score > bestScore && textLen > 200) {
            bestScore = score;
            best = el;
          }
        });
        root = best;
      }
      if (!root) root = document.body || document.documentElement;
      const out = [];
      const stack = [{ node: root, exit: false }];
      let charCount = 0;
      const limit = 16000;
      const push = (s) => {
        if (!s || charCount >= limit) return;
        out.push(s);
        charCount += s.length;
      };
      while (stack.length && charCount < limit) {
        const frame = stack.pop();
        const node = frame.node;
        if (!node) continue;
        if (node.nodeType === 3) {
          const txt = (node.nodeValue || '').replace(/\s+/g, ' ');
          if (txt.trim()) push(txt);
          continue;
        }
        if (node.nodeType !== 1) continue;
        const tag = node.tagName.toUpperCase();
        if (skip.has(tag) || boilerplate.has(tag) || node.getAttribute('aria-hidden') === 'true') continue;
        if (frame.exit) {
          if (tag === 'CODE' && node.parentElement?.tagName !== 'PRE') push('`');
          else if (tag === 'PRE') push('\n```\n');
          else if (tag === 'A' && node.getAttribute('href')) push('](' + node.getAttribute('href') + ')');
          else if (blocks.has(tag)) push('\n');
          continue;
        }
        if (tag === 'BR') { push('\n'); continue; }
        if (tag === 'HR') { push('\n---\n'); continue; }
        if (tag === 'IMG') {
          const src = node.getAttribute('src') || '';
          const alt = (node.getAttribute('alt') || '').trim();
          if (src) push('![' + alt + '](' + src + ')');
          continue;
        }
        if (/^H[1-6]$/.test(tag)) push('\n' + '#'.repeat(Number(tag[1])) + ' ');
        else if (tag === 'LI') push('\n- ');
        else if (tag === 'BLOCKQUOTE') push('\n> ');
        else if (tag === 'PRE') push('\n```\n');
        else if (tag === 'CODE' && node.parentElement?.tagName !== 'PRE') push('`');
        else if (tag === 'A' && node.getAttribute('href')) push('[');
        else if (tag === 'TR') push('\n| ');
        else if (tag === 'TD' || tag === 'TH') push(' | ');
        else if (blocks.has(tag)) push('\n');
        stack.push({ node, exit: true });
        for (let i = node.childNodes.length - 1; i >= 0; i--) {
          stack.push({ node: node.childNodes[i], exit: false });
        }
      }
      return out.join('').replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim().slice(0, limit);
    })();
    """#

    /// Extracts the highest-priority raster favicon URL from the loaded document.
    static let extractFaviconURLJS = #"""
    (() => {
      const links = Array.from(document.querySelectorAll('link[rel]')).filter((el) => {
        const rel = (el.getAttribute('rel') || '').toLowerCase();
        return rel.split(/\s+/).includes('icon') || rel === 'apple-touch-icon';
      });
      const scored = links.map((el) => {
        const href = el.getAttribute('href') || '';
        const type = (el.getAttribute('type') || '').toLowerCase();
        const rel = (el.getAttribute('rel') || '').toLowerCase();
        const sizes = (el.getAttribute('sizes') || '').toLowerCase();
        if (!href || type.includes('svg')) return null;
        let score = rel.includes('icon') ? 10 : 5;
        if (sizes.includes('32x32') || sizes.includes('64x64')) score += 5;
        if (type.includes('png')) score += 2;
        try {
          const resolved = new URL(href, location.href);
          if (resolved.pathname.toLowerCase().endsWith('.svg')) return null;
          return { url: resolved.href, score };
        } catch (_) { return null; }
      }).filter(Boolean).sort((a, b) => b.score - a.score);
      if (scored.length) return scored[0].url;
      try { return new URL('/favicon.ico', location.origin).href; } catch (_) { return ''; }
    })();
    """#

    /// Extracts visible links (deduplicated) for Obscura-style --dump links / MCP inspection.
    static let extractLinksJS = #"""
    (() => {
      const seen = new Set();
      const links = [];
      document.querySelectorAll('a[href]').forEach((a) => {
        if (links.length >= 120) return;
        const href = a.href || a.getAttribute('href') || '';
        if (!href || seen.has(href) || href.startsWith('javascript:')) return;
        seen.add(href);
        const text = (a.innerText || a.getAttribute('aria-label') || '').trim().replace(/\s+/g, ' ').slice(0, 100);
        links.push({ text, href });
      });
      return JSON.stringify(links);
    })();
    """#

    /// Detects visible forms and input controls without exposing password values.
    static let detectFormsJS = #"""
    (() => {
      const forms = [];
      document.querySelectorAll('form').forEach((f, idx) => {
        if (forms.length >= 25) return;
        const fields = [];
        f.querySelectorAll('input,select,textarea,button').forEach((el) => {
          if (fields.length >= 20) return;
          fields.push({
            tag: el.tagName.toLowerCase(),
            type: el.getAttribute('type') || '',
            name: el.getAttribute('name') || el.id || '',
            placeholder: el.getAttribute('placeholder') || ''
          });
        });
        forms.push({ index: idx, action: f.getAttribute('action') || location.href, method: (f.getAttribute('method') || 'GET').toUpperCase(), fields });
      });
      return JSON.stringify(forms);
    })();
    """#

    /// Lightweight console capture bridge forwarding bounded, rate-limited warnings/errors to
    /// Agent Drawer Diagnostics without stalling social media SPAs on large/circular objects.
    static let consoleCaptureJS = #"""
    (() => {
      if (location.protocol === 'kestrel:' || window.__kestrelConsoleHooked) return;
      window.__kestrelConsoleHooked = true;
      const WINDOW_MS = 1000;
      const MAX_PER_WINDOW = 10;
      const buckets = {
        info: { winStart: 0, winCount: 0, lastMsg: '' },
        error: { winStart: 0, winCount: 0, lastMsg: '' }
      };
      const formatArg = (a) => {
        if (typeof a === 'string') return a.slice(0, 160);
        if (a === null || a === undefined) return String(a);
        if (typeof a !== 'object') return String(a).slice(0, 80);
        if (a instanceof Error) return (a.name + ': ' + (a.message || '')).slice(0, 160);
        if (typeof Node !== 'undefined' && a instanceof Node) return '[Node ' + (a.nodeName || '') + ']';
        try {
          const seen = new WeakSet();
          return JSON.stringify(a, (_, v) => {
            if (v && typeof v === 'object') {
              if (seen.has(v)) return '[Circular]';
              seen.add(v);
            }
            return v;
          }).slice(0, 160);
        } catch (_) {
          return '[Object]';
        }
      };
      ['log', 'info', 'warn', 'error'].forEach((lvl) => {
        const orig = console[lvl];
        const bucket = (lvl === 'warn' || lvl === 'error') ? buckets.error : buckets.info;
        console[lvl] = function(...args) {
          try {
            const now = Date.now();
            if (now - bucket.winStart >= WINDOW_MS) {
              bucket.winStart = now;
              bucket.winCount = 0;
              bucket.lastMsg = '';
            }
            if (bucket.winCount < MAX_PER_WINDOW) {
              const msg = args.slice(0, 6).map(formatArg).join(' ').slice(0, 240);
              const sig = lvl + ':' + msg;
              if (sig !== bucket.lastMsg) {
                bucket.lastMsg = sig;
                bucket.winCount += 1;
                window.webkit?.messageHandlers?.kestrel?.postMessage({ type: 'consoleLog', level: lvl, message: msg, source: location.host });
              }
            }
          } catch (_) {}
          return orig && orig.apply(console, args);
        };
      });
    })();
    """#

    /// Status-only fetch/XHR capture bridge feeding Agent Drawer Diagnostics and post-action
    /// verification deltas. Skips high-frequency binary media chunks & static assets and coalesces
    /// outbound IPC into bounded batches so social media feeds stay fast and cool.
    /// Never reads or forwards headers, cookies, or request/response bodies.
    static let networkCaptureJS = #"""
    (() => {
      if (location.protocol === 'kestrel:' || window.__kestrelNetworkHooked) return;
      window.__kestrelNetworkHooked = true;
      const STATIC_EXT_RE = /\.(?:mp4|m4s|m4a|m4v|ts|webm|aac|mp3|ogg|m3u8|mpd|woff2?|ttf|otf|png|jpe?g|webp|avif|gif|ico|svg)(?:$|\?)/i;
      const STREAM_PATH_RE = /\/videoplayback\b/i;
      const MAX_QUEUE = 40;
      const MAX_BATCH = 20;
      const FLUSH_MS = 250;
      let queue = [];
      let flushTimer = null;
      let lastKey = '';

      const flush = () => {
        flushTimer = null;
        if (!queue.length) return;
        const batch = queue.splice(0, MAX_BATCH);
        try {
          window.webkit?.messageHandlers?.kestrel?.postMessage({
            type: 'networkEventBatch',
            events: batch
          });
        } catch (_) {}
        if (queue.length) {
          flushTimer = setTimeout(flush, FLUSH_MS);
        }
      };

      const enqueue = (rawUrl, method, status, source) => {
        try {
          const u = new URL(String(rawUrl || ''), location.href);
          if (u.protocol !== 'http:' && u.protocol !== 'https:') return;
          if (STATIC_EXT_RE.test(u.pathname) || STREAM_PATH_RE.test(u.pathname)) return;
          u.username = '';
          u.password = '';
          u.search = '';
          u.hash = '';
          const cleanUrl = u.toString().slice(0, 512);
          const m = String(method || 'GET').toUpperCase().slice(0, 12);
          const s = String(status || 'network_error').slice(0, 24);
          const key = m + ' ' + s + ' ' + cleanUrl + ' ' + source;
          if (key === lastKey && queue.length > 0) return;
          lastKey = key;
          if (queue.length >= MAX_QUEUE) queue.shift();
          queue.push({ url: cleanUrl, method: m, status: s, source });
          if (flushTimer === null) {
            flushTimer = setTimeout(flush, FLUSH_MS);
          }
        } catch (_) {}
      };

      window.addEventListener('pagehide', () => {
        if (flushTimer !== null) {
          clearTimeout(flushTimer);
          flushTimer = null;
        }
        flush();
      });

      if (typeof window.fetch === 'function') {
        const origFetch = window.fetch;
        window.fetch = function(input, init) {
          const rawUrl = (typeof input === 'string' || input instanceof URL) ? String(input) : (input && input.url ? String(input.url) : '');
          const method = (init && init.method) || (input && typeof input === 'object' && input.method) || 'GET';
          return origFetch.apply(this, arguments).then(
            (res) => { enqueue(res && res.url ? res.url : rawUrl, method, res ? res.status : 'network_error', 'fetch'); return res; },
            (err) => { enqueue(rawUrl, method, err && err.name === 'AbortError' ? 'aborted' : 'network_error', 'fetch'); throw err; }
          );
        };
      }
      if (typeof XMLHttpRequest === 'function' && XMLHttpRequest.prototype) {
        const meta = new WeakMap();
        const origOpen = XMLHttpRequest.prototype.open;
        const origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          meta.set(this, { method: method || 'GET', url: url || '' });
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
          const info = meta.get(this);
          if (info) {
            let reported = false;
            const report = (st) => {
              if (reported) return;
              reported = true;
              enqueue(this.responseURL || info.url, info.method, st, 'xhr');
            };
            this.addEventListener('load', () => report(this.status || 'network_error'), { once: true });
            this.addEventListener('error', () => report('network_error'), { once: true });
            this.addEventListener('abort', () => report('aborted'), { once: true });
          }
          return origSend.apply(this, arguments);
        };
      }
    })();
    """#

    /// Public-API HTML5 media playback observer forwarding throttled state to the tab row indicator.
    /// Runs in all frames (skips `kestrel:` internal pages) and checks `paused === false && !ended`.
    static let mediaObserverJS = #"""
    (() => {
      'use strict';
      if (location.protocol === 'kestrel:' || window.__kestrelMediaObserverInstalled) return;
      window.__kestrelMediaObserverInstalled = true;

      let timer = null;
      let lastKey = '';
      const frameId = (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function')
        ? crypto.randomUUID()
        : (Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10));
      const isMedia = (el) => el && (el.tagName === 'AUDIO' || el.tagName === 'VIDEO');

      const snapshot = () => {
        const forceMuted = window.__kestrelMuted === true;
        const nodes = document.querySelectorAll('audio, video');
        let playing = false;
        let activeCount = 0;
        let mutedCount = 0;
        for (const el of nodes) {
          if (el.paused === false && !el.ended) {
            const isElMuted = el.muted || el.volume === 0;
            activeCount += 1;
            if (isElMuted) mutedCount += 1;
            if (forceMuted || !isElMuted) {
              playing = true;
            }
          }
        }
        const muted = forceMuted || (activeCount > 0 && mutedCount === activeCount);
        return { playing, muted };
      };

      const emit = () => {
        timer = null;
        try {
          const st = snapshot();
          const key = (st.playing ? '1' : '0') + ':' + (st.muted ? '1' : '0');
          if (key === lastKey) return;
          lastKey = key;
          window.webkit?.messageHandlers?.kestrel?.postMessage({
            type: 'mediaState',
            playing: st.playing,
            muted: st.muted,
            frameId
          });
        } catch (_) {}
      };

      const scheduleEmit = () => {
        if (timer !== null) return;
        timer = setTimeout(emit, 120);
      };

      ['play', 'playing', 'pause', 'ended', 'volumechange'].forEach((evt) => {
        document.addEventListener(evt, (e) => {
          const el = e.target;
          if (!isMedia(el)) return;
          if (evt === 'volumechange') {
            if (window.__kestrelMuted === true && !el.muted) {
              if (el.dataset.__kestrelWasMuted === undefined) {
                el.dataset.__kestrelWasMuted = '0';
              }
              el.muted = true;
            } else if (el.paused || el.ended) {
              return;
            }
          }
          scheduleEmit();
        }, true);
      });
      window.addEventListener('pagehide', () => {
        if (timer !== null) {
          clearTimeout(timer);
          timer = null;
        }
        if (lastKey.startsWith('1:')) {
          lastKey = '0:0';
          try {
            window.webkit?.messageHandlers?.kestrel?.postMessage({
              type: 'mediaState',
              playing: false,
              muted: window.__kestrelMuted === true,
              frameId
            });
          } catch (_) {}
        }
      });
    })();
    """#

    /// Best-effort public-API HTML5 mute helper. Saves prior muted state in `dataset.__kestrelWasMuted`
    /// and watches newly inserted `<audio>`/`<video>` elements via `MutationObserver` while muted.
    static func setMediaMutedJS(_ muted: Bool) -> String {
        if muted {
            return #"""
            (() => {
              'use strict';
              window.__kestrelMuted = true;
              const applyMute = (el) => {
                if (!el || (el.tagName !== 'AUDIO' && el.tagName !== 'VIDEO')) return;
                if (el.dataset.__kestrelWasMuted === undefined) {
                  el.dataset.__kestrelWasMuted = el.muted ? '1' : '0';
                }
                el.muted = true;
              };
              document.querySelectorAll('audio, video').forEach(applyMute);
              if (!window.__kestrelMuteObserver && typeof MutationObserver === 'function') {
                const obs = new MutationObserver((mutations) => {
                  if (window.__kestrelMuted !== true) return;
                  for (const m of mutations) {
                    for (const node of m.addedNodes) {
                      if (!node || node.nodeType !== 1) continue;
                      if (node.tagName === 'AUDIO' || node.tagName === 'VIDEO') {
                        applyMute(node);
                      } else if (typeof node.querySelectorAll === 'function') {
                        node.querySelectorAll('audio, video').forEach(applyMute);
                      }
                    }
                  }
                });
                const root = document.documentElement || document;
                if (root) obs.observe(root, { childList: true, subtree: true });
                window.__kestrelMuteObserver = obs;
              }
            })();
            """#
        }
        return #"""
        (() => {
          'use strict';
          window.__kestrelMuted = false;
          if (window.__kestrelMuteObserver) {
            try { window.__kestrelMuteObserver.disconnect(); } catch (_) {}
            window.__kestrelMuteObserver = null;
          }
          document.querySelectorAll('audio, video').forEach((el) => {
            if (el.dataset.__kestrelWasMuted !== undefined) {
              el.muted = (el.dataset.__kestrelWasMuted === '1');
              delete el.dataset.__kestrelWasMuted;
            }
          });
        })();
        """#
    }

    static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arr = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return "\(arr)[0]"
    }

    /// Counts visible text-node matches in `document.body` (capped at 1000 so `> 999` renders as `"999+"`).
    /// Skips non-content tags (`SCRIPT`, `STYLE`, `NOSCRIPT`, `TEXTAREA`, `INPUT`).
    static func countFindMatchesJS(query: String, caseSensitive: Bool) -> String {
        let qExpr = jsonLiteral(query)
        let csExpr = caseSensitive ? "true" : "false"
        return """
        (() => {
          const rawQuery = \(qExpr);
          if (!rawQuery || !document.body) return 0;
          const caseSens = \(csExpr);
          const needle = caseSens ? rawQuery : rawQuery.toLowerCase();
          const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEXTAREA', 'INPUT']);
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
            acceptNode(node) {
              const p = node.parentElement;
              if (!p || skip.has(p.tagName)) return NodeFilter.FILTER_REJECT;
              return NodeFilter.FILTER_ACCEPT;
            }
          });
          let count = 0;
          let node;
          while ((node = walker.nextNode()) !== null) {
            const text = node.nodeValue || '';
            if (!text) continue;
            const hay = caseSens ? text : text.toLowerCase();
            let pos = 0;
            let idx;
            while ((idx = hay.indexOf(needle, pos)) !== -1) {
              count += 1;
              if (count >= 1000) return 1000;
              pos = idx + needle.length;
            }
          }
          return count;
        })();
        """
    }

    /// Resolves the `href` of the nearest `a[href]` element at CSS viewport coordinates `(x, y)`.
    static func linkURLAtPointJS(x: Int, y: Int) -> String {
        """
        (() => {
          const el = document.elementFromPoint(\(x), \(y));
          if (!el || typeof el.closest !== 'function') return '';
          const anchor = el.closest('a[href]');
          return anchor ? String(anchor.href || '') : '';
        })();
        """
    }

    /// Resolves the best downloadable image URL (`<img>`, SVG `<image>`, `<canvas>`,
    /// CSS `background-image`, same-origin `<iframe>`, or standalone image document)
    /// at CSS viewport coordinates `(x, y)`.
    static func imageURLAtPointJS(x: Int, y: Int) -> String {
        """
        (() => {
          const resolveURL = (raw, base) => {
            if (!raw) return '';
            const trimmed = String(raw).trim();
            if (!trimmed) return '';
            if (trimmed.startsWith('data:') || trimmed.startsWith('blob:')) return trimmed;
            try { return new URL(trimmed, base).href; } catch (_) { return ''; }
          };
          const extractFromElement = (el, base) => {
            if (!el || el.nodeType !== 1) return '';
            const tag = (el.tagName || '').toUpperCase();
            if (tag === 'IMG') {
              return resolveURL(el.currentSrc || el.getAttribute('src') || '', base);
            }
            if (tag === 'PICTURE' && typeof el.querySelector === 'function') {
              const img = el.querySelector('img');
              if (img) return resolveURL(img.currentSrc || img.getAttribute('src') || '', base);
            }
            if (tag === 'IMAGE') {
              const href = (el.href && typeof el.href.baseVal === 'string' ? el.href.baseVal : '')
                || el.getAttribute('href')
                || el.getAttribute('xlink:href')
                || '';
              return resolveURL(href, base);
            }
            if (tag === 'CANVAS' && typeof el.toDataURL === 'function') {
              try {
                const dataUrl = el.toDataURL('image/png');
                if (dataUrl && dataUrl.startsWith('data:image/')) return dataUrl;
              } catch (_) {}
            }
            if (typeof getComputedStyle === 'function') {
              try {
                const bg = (el.ownerDocument?.defaultView || window).getComputedStyle(el).backgroundImage || '';
                const match = bg.match(/url\\((["']?)([^"')]+)\\1\\)/i);
                if (match && match[2]) {
                  return resolveURL(match[2], base);
                }
              } catch (_) {}
            }
            return '';
          };
          const searchDoc = (doc, cx, cy, depth) => {
            if (!doc || depth > 3) return '';
            const base = doc.location?.href || location.href;
            const list = typeof doc.elementsFromPoint === 'function'
              ? doc.elementsFromPoint(cx, cy)
              : [doc.elementFromPoint(cx, cy)].filter(Boolean);
            for (const el of list) {
              const found = extractFromElement(el, base);
              if (found) return found;
              if (el && (el.tagName || '').toUpperCase() === 'IFRAME') {
                try {
                  const childDoc = el.contentDocument;
                  if (childDoc) {
                    const rect = el.getBoundingClientRect();
                    const nested = searchDoc(childDoc, cx - rect.left, cy - rect.top, depth + 1);
                    if (nested) return nested;
                  }
                } catch (_) {}
              }
            }
            if ((doc.contentType || '').toLowerCase().startsWith('image/')) {
              const img = doc.images && doc.images[0];
              if (img) {
                const found = resolveURL(img.currentSrc || img.getAttribute('src') || '', base);
                if (found) return found;
              }
              return resolveURL(base, base);
            }
            return '';
          };
          return searchDoc(document, \(x), \(y), 0);
        })();
        """
    }

    /// Chrome/Brave-style single-window HTML5 Fullscreen API bridge.
    /// Keeps the WKWebView mounted in MainWindowController (no detached WKFullScreenWindow or
    /// placeholder-view flash), expands the target element edge-to-edge on pure #000000 black,
    /// and coordinates with NSWindow.toggleFullScreen(_:) so YouTube enters/exits cleanly.
    static let elementFullscreenBridgeJS = #"""
    (() => {
      'use strict';
      if (location.protocol === 'kestrel:' || window.__kestrelFullscreenBridgeInstalled) return;
      window.__kestrelFullscreenBridgeInstalled = true;

      const STYLE_ID = '__kestrel-fullscreen-style';
      const CSS_TEXT = [
        'html[data-kestrel-fs="1"], html[data-kestrel-fs="1"] body {',
        '  overflow: hidden !important;',
        '  background: #000 !important;',
        '}',
        '[data-kestrel-fs-ancestor="1"] {',
        '  transform: none !important;',
        '  -webkit-transform: none !important;',
        '  filter: none !important;',
        '  -webkit-filter: none !important;',
        '  backdrop-filter: none !important;',
        '  -webkit-backdrop-filter: none !important;',
        '  perspective: none !important;',
        '  clip-path: none !important;',
        '  contain: none !important;',
        '  will-change: auto !important;',
        '  overflow: visible !important;',
        '  z-index: auto !important;',
        '  opacity: 1 !important;',
        '}',
        '[data-kestrel-fs-el="1"] {',
        '  position: fixed !important;',
        '  top: 0 !important;',
        '  left: 0 !important;',
        '  right: 0 !important;',
        '  bottom: 0 !important;',
        '  width: 100vw !important;',
        '  height: 100vh !important;',
        '  max-width: none !important;',
        '  max-height: none !important;',
        '  min-width: 0 !important;',
        '  min-height: 0 !important;',
        '  margin: 0 !important;',
        '  padding: 0 !important;',
        '  border: 0 !important;',
        '  border-radius: 0 !important;',
        '  transform: none !important;',
        '  z-index: 2147483647 !important;',
        '  background: #000 !important;',
        '  box-sizing: border-box !important;',
        '}',
        'video[data-kestrel-fs-el="1"] {',
        '  object-fit: contain !important;',
        '}'
      ].join('\n');

      let fsElement = null;
      let activeChildFrame = null;
      let savedScroll = null;
      let exitWaiters = [];
      let exitFallbackTimer = null;
      const isTopFrame = (window.top === window.self);

      const ensureStyle = () => {
        if (document.getElementById(STYLE_ID)) return;
        const style = document.createElement('style');
        style.id = STYLE_ID;
        style.textContent = CSS_TEXT;
        (document.head || document.documentElement).appendChild(style);
      };

      const dispatchFSChange = (target) => {
        const node = (target && target.isConnected) ? target : document;
        try { node.dispatchEvent(new Event('fullscreenchange', { bubbles: true, composed: true })); } catch (_) {}
        try { node.dispatchEvent(new Event('webkitfullscreenchange', { bubbles: true, composed: true })); } catch (_) {}
      };

      const dispatchResize = () => {
        try { window.dispatchEvent(new Event('resize')); } catch (_) {}
      };

      const markFullscreenDOM = (el) => {
        ensureStyle();
        clearFullscreenDOM();
        if (isTopFrame) {
          savedScroll = { x: window.scrollX || 0, y: window.scrollY || 0 };
        }
        el.setAttribute('data-kestrel-fs-el', '1');
        // Walk across ShadowRoot boundaries so Shadow DOM video players (X, Reddit, custom players)
        // don't get clipped by ancestor transforms/overflow/containment.
        let p = el.parentElement || (el.getRootNode && el.getRootNode().host) || null;
        while (p && p !== document.documentElement) {
          if (p.setAttribute) p.setAttribute('data-kestrel-fs-ancestor', '1');
          p = p.parentElement || (p.getRootNode && p.getRootNode().host) || null;
        }
        document.documentElement.setAttribute('data-kestrel-fs', '1');
      };

      const clearFullscreenDOM = () => {
        document.documentElement.removeAttribute('data-kestrel-fs');
        document.querySelectorAll('[data-kestrel-fs-el="1"]').forEach((n) => n.removeAttribute('data-kestrel-fs-el'));
        document.querySelectorAll('[data-kestrel-fs-ancestor="1"]').forEach((n) => n.removeAttribute('data-kestrel-fs-ancestor'));
      };

      const resolveExitWaiters = () => {
        if (exitFallbackTimer) {
          clearTimeout(exitFallbackTimer);
          exitFallbackTimer = null;
        }
        const pending = exitWaiters;
        exitWaiters = [];
        pending.forEach((r) => { try { r(); } catch (_) {} });
      };

      const applyDOMExit = () => {
        const prev = fsElement;
        const child = activeChildFrame;
        fsElement = null;
        activeChildFrame = null;
        clearFullscreenDOM();
        if (child && child.contentWindow) {
          try { child.contentWindow.postMessage({ __kestrelFs: 'applyExit' }, '*'); } catch (_) {}
        }
        if (prev || child) {
          dispatchFSChange(prev || document);
        }
        if (savedScroll) {
          const sx = savedScroll.x;
          const sy = savedScroll.y;
          savedScroll = null;
          requestAnimationFrame(() => {
            try { window.scrollTo({ left: sx, top: sy, behavior: 'instant' }); } catch (_) {}
            dispatchResize();
          });
        } else {
          requestAnimationFrame(dispatchResize);
        }
        resolveExitWaiters();
      };

      window.__kestrelApplyFullscreenExit = applyDOMExit;
      window.__kestrelNotifyFullscreenResize = () => {
        requestAnimationFrame(() => {
          dispatchResize();
          setTimeout(dispatchResize, 60);
        });
      };

      const postNative = (type) => {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kestrel) {
            window.webkit.messageHandlers.kestrel.postMessage({ type });
            return true;
          }
        } catch (_) {}
        return false;
      };

      const enterElement = (el) => {
        if (!el || el.nodeType !== 1) return Promise.reject(new TypeError('Invalid fullscreen element'));
        if (fsElement === el) return Promise.resolve();
        markFullscreenDOM(el);
        fsElement = el;
        dispatchFSChange(el);
        if (isTopFrame) {
          postNative('enterElementFullscreen');
        } else {
          try { window.parent.postMessage({ __kestrelFs: 'enter' }, '*'); } catch (_) {}
        }
        requestAnimationFrame(dispatchResize);
        return Promise.resolve();
      };

      const requestExit = () => {
        if (!fsElement && !activeChildFrame) return Promise.resolve();
        return new Promise((resolve) => {
          exitWaiters.push(resolve);
          if (isTopFrame) {
            const sent = postNative('exitElementFullscreen');
            if (!sent) {
              applyDOMExit();
              return;
            }
          } else {
            try { window.parent.postMessage({ __kestrelFs: 'exit' }, '*'); } catch (_) {}
          }
          if (!exitFallbackTimer) {
            exitFallbackTimer = setTimeout(applyDOMExit, 1200);
          }
        });
      };

      const defineGetter = (proto, prop, getter) => {
        try {
          Object.defineProperty(proto, prop, {
            configurable: true,
            enumerable: true,
            get: getter
          });
        } catch (_) {}
      };

      const defineMethod = (proto, prop, fn) => {
        try {
          Object.defineProperty(proto, prop, {
            configurable: true,
            writable: true,
            value: fn
          });
        } catch (_) {}
      };

      defineMethod(Element.prototype, 'requestFullscreen', function() { return enterElement(this); });
      defineMethod(Element.prototype, 'webkitRequestFullscreen', function() { return enterElement(this); });
      defineMethod(Element.prototype, 'webkitRequestFullScreen', function() { return enterElement(this); });

      defineMethod(Document.prototype, 'exitFullscreen', requestExit);
      defineMethod(Document.prototype, 'webkitExitFullscreen', requestExit);
      defineMethod(Document.prototype, 'webkitCancelFullScreen', requestExit);

      const getFSEl = () => fsElement;
      const getFSActive = () => Boolean(fsElement);
      defineGetter(Document.prototype, 'fullscreenElement', getFSEl);
      defineGetter(Document.prototype, 'webkitFullscreenElement', getFSEl);
      defineGetter(Document.prototype, 'webkitCurrentFullScreenElement', getFSEl);
      defineGetter(Document.prototype, 'fullscreen', getFSActive);
      defineGetter(Document.prototype, 'webkitIsFullScreen', getFSActive);
      defineGetter(Document.prototype, 'fullscreenEnabled', () => true);
      defineGetter(Document.prototype, 'webkitFullscreenEnabled', () => true);

      if (typeof ShadowRoot !== 'undefined') {
        defineGetter(ShadowRoot.prototype, 'fullscreenElement', getFSEl);
      }

      // Cross-origin iframe propagation verified strictly against child iframe contentWindow or parent.
      window.addEventListener('message', (e) => {
        const d = e.data;
        if (!d || typeof d !== 'object' || typeof d.__kestrelFs !== 'string') return;
        if (d.__kestrelFs === 'applyExit') {
          if (!isTopFrame && e.source === window.parent) {
            applyDOMExit();
          }
          return;
        }
        if (d.__kestrelFs === 'enter') {
          const iframes = document.querySelectorAll('iframe');
          for (const frame of iframes) {
            if (frame.contentWindow === e.source) {
              activeChildFrame = frame;
              markFullscreenDOM(frame);
              fsElement = frame;
              dispatchFSChange(frame);
              if (isTopFrame) {
                postNative('enterElementFullscreen');
              } else {
                try { window.parent.postMessage({ __kestrelFs: 'enter' }, '*'); } catch (_) {}
              }
              requestAnimationFrame(dispatchResize);
              break;
            }
          }
          return;
        }
        if (d.__kestrelFs === 'exit') {
          if (activeChildFrame && activeChildFrame.contentWindow === e.source) {
            requestExit();
          }
        }
      });

      // Match Chrome/Brave: Escape immediately exits active fullscreen.
      window.addEventListener('keydown', (e) => {
        if (e.key === 'Escape' && (fsElement || activeChildFrame)) {
          e.preventDefault();
          e.stopPropagation();
          requestExit();
        }
      }, true);

      // Release fullscreen if an SPA route change (popstate, hashchange, pushState, replaceState)
      // detaches the fullscreen element (prevents stuck scroll lock).
      const checkDetachedFullscreen = () => {
        if (fsElement && !fsElement.isConnected) {
          requestExit();
        }
      };
      window.addEventListener('popstate', checkDetachedFullscreen);
      window.addEventListener('hashchange', checkDetachedFullscreen);
      if (typeof history !== 'undefined') {
        ['pushState', 'replaceState'].forEach((fn) => {
          const orig = history[fn];
          if (typeof orig !== 'function') return;
          history[fn] = function() {
            const ret = orig.apply(this, arguments);
            if (fsElement) setTimeout(checkDetachedFullscreen, 0);
            return ret;
          };
        });
      }

      // Ensure native window chrome always restores if the page unloads while fullscreen.
      window.addEventListener('pagehide', () => {
        if (isTopFrame && (fsElement || activeChildFrame)) {
          clearFullscreenDOM();
          fsElement = null;
          activeChildFrame = null;
          postNative('exitElementFullscreen');
        }
      });
    })();
    """#

    private static let findRefHelperJS = """
      const findRefEl = (ref) => {
        const sel = '[data-kestrel-ref="' + CSS.escape(ref) + '"]';
        const search = (root, depth) => {
          if (!root || depth > 4) return null;
          const hit = root.querySelector(sel);
          if (hit) return hit;
          const all = root.querySelectorAll('*');
          for (const node of all) {
            if (node.shadowRoot) {
              const nested = search(node.shadowRoot, depth + 1);
              if (nested) return nested;
            }
            if (node.tagName === 'IFRAME') {
              try {
                if (node.contentDocument) {
                  const nested = search(node.contentDocument, depth + 1);
                  if (nested) return nested;
                }
              } catch (_) {}
            }
          }
          return null;
        };
        return search(document, 0);
      };
    """

    static func preflightRefJS(
        _ refID: String,
        isFill: Bool = false,
        expectedEpoch: Int? = nil,
        expectedLabel: String? = nil
    ) -> String {
        let refExpr = jsonLiteral(refID)
        let epochExpr = expectedEpoch.map(String.init) ?? "null"
        let labelExpr = expectedLabel.map(jsonLiteral) ?? "null"
        let checkReadOnly = isFill ? "el.readOnly || " : ""
        let disabledReason = isFill ? "disabled_or_readonly" : "disabled"
        return """
        (() => {
          const ref = \(refExpr);
          const expectedEpoch = \(epochExpr);
          const expectedLabel = \(labelExpr);
          const currentEpoch = Number(window.__kestrelSnapshotEpoch || 0);
          if (expectedEpoch !== null && currentEpoch !== expectedEpoch) {
            return JSON.stringify({ ok: false, reason: 'stale_epoch', actual_epoch: currentEpoch });
          }
        \(findRefHelperJS)
          const el = findRefEl(ref);
          if (!el) return JSON.stringify({ ok: false, reason: 'not_found', actual_epoch: currentEpoch });
          const actualLabel = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').trim().replace(/\\s+/g, ' ').slice(0, 72);
          if (expectedLabel && (!actualLabel || !actualLabel.toLowerCase().includes(expectedLabel.toLowerCase()))) {
            return JSON.stringify({ ok: false, reason: 'label_mismatch', actual_label: actualLabel });
          }
          if (el.disabled || \(checkReadOnly)el.getAttribute('aria-disabled') === 'true') {
            return JSON.stringify({ ok: false, reason: '\(disabledReason)' });
          }
          return JSON.stringify({ ok: true, reason: 'ready', actual_epoch: currentEpoch, actual_label: actualLabel });
        })();
        """
    }

    static func clickRefJS(
        _ refID: String,
        expectedEpoch: Int? = nil,
        expectedLabel: String? = nil,
        force: Bool = false
    ) -> String {
        let refExpr = jsonLiteral(refID)
        let epochExpr = expectedEpoch.map(String.init) ?? "null"
        let labelExpr = expectedLabel.map(jsonLiteral) ?? "null"
        let forceExpr = force ? "true" : "false"
        return """
        (() => {
          const ref = \(refExpr);
          const expectedEpoch = \(epochExpr);
          const expectedLabel = \(labelExpr);
          const force = \(forceExpr);
          const currentEpoch = Number(window.__kestrelSnapshotEpoch || 0);
          if (expectedEpoch !== null && currentEpoch !== expectedEpoch) {
            return JSON.stringify({ ok: false, reason: 'stale_epoch', actual_epoch: currentEpoch });
          }
        \(findRefHelperJS)
          const el = findRefEl(ref);
          if (!el) return JSON.stringify({ ok: false, reason: 'not_found', actual_epoch: currentEpoch });
          const actualLabel = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').trim().replace(/\\s+/g, ' ').slice(0, 72);
          if (expectedLabel && (!actualLabel || !actualLabel.toLowerCase().includes(expectedLabel.toLowerCase()))) {
            return JSON.stringify({ ok: false, reason: 'label_mismatch', actual_label: actualLabel });
          }
          if (el.disabled || el.getAttribute('aria-disabled') === 'true') {
            return JSON.stringify({ ok: false, reason: 'disabled' });
          }
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          const r = el.getBoundingClientRect();
          if (r.width === 0 || r.height === 0) {
            return JSON.stringify({ ok: false, reason: 'hidden' });
          }
          const doc = el.ownerDocument || document;
          const view = doc.defaultView || window;
          if (!force && typeof doc.elementFromPoint === 'function') {
            let top = doc.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
            while (top && top !== el && !el.contains(top)) {
              const cs = view.getComputedStyle(top);
              if (cs.pointerEvents !== 'none') {
                const blocker = (top.tagName || '').toLowerCase() + (top.id ? '#' + top.id : '');
                return JSON.stringify({ ok: false, reason: 'occluded', occluded_by: blocker });
              }
              top = top.parentElement;
            }
          }
          el.click();
          return JSON.stringify({ ok: true, reason: 'clicked', actual_epoch: currentEpoch });
        })();
        """
    }

    static func fillRefJS(
        _ refID: String,
        value: String,
        expectedEpoch: Int? = nil,
        expectedLabel: String? = nil
    ) -> String {
        let refExpr = jsonLiteral(refID)
        let valExpr = jsonLiteral(value)
        let epochExpr = expectedEpoch.map(String.init) ?? "null"
        let labelExpr = expectedLabel.map(jsonLiteral) ?? "null"
        return """
        (() => {
          const ref = \(refExpr);
          const val = \(valExpr);
          const expectedEpoch = \(epochExpr);
          const expectedLabel = \(labelExpr);
          const currentEpoch = Number(window.__kestrelSnapshotEpoch || 0);
          if (expectedEpoch !== null && currentEpoch !== expectedEpoch) {
            return JSON.stringify({ ok: false, reason: 'stale_epoch', actual_epoch: currentEpoch });
          }
        \(findRefHelperJS)
          const el = findRefEl(ref);
          if (!el) return JSON.stringify({ ok: false, reason: 'not_found', actual_epoch: currentEpoch });
          const actualLabel = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').trim().replace(/\\s+/g, ' ').slice(0, 72);
          if (expectedLabel && (!actualLabel || !actualLabel.toLowerCase().includes(expectedLabel.toLowerCase()))) {
            return JSON.stringify({ ok: false, reason: 'label_mismatch', actual_label: actualLabel });
          }
          if (el.disabled || el.readOnly || el.getAttribute('aria-disabled') === 'true') {
            return JSON.stringify({ ok: false, reason: 'disabled_or_readonly' });
          }
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          el.focus();
          const doc = el.ownerDocument || document;
          if (el.isContentEditable) {
            if (doc.activeElement !== el) {
              return JSON.stringify({ ok: false, reason: 'focus_failed' });
            }
            doc.execCommand('selectAll', false, null);
            doc.execCommand('insertText', false, val);
            const matched = (el.textContent || '').trim() === val.trim();
            return JSON.stringify({ ok: matched, reason: matched ? 'filled' : 'value_rejected', value_matched: matched, actual_length: el.type === 'password' ? null : (el.textContent || '').length });
          }
          const proto = el.tagName === 'TEXTAREA'
            ? HTMLTextAreaElement.prototype
            : (el.tagName === 'INPUT' ? HTMLInputElement.prototype : null);
          const setter = proto ? Object.getOwnPropertyDescriptor(proto, 'value')?.set : null;
          if (setter) setter.call(el, val); else el.value = val;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          const matched = (el.value === val);
          return JSON.stringify({ ok: matched, reason: matched ? 'filled' : 'value_rejected', value_matched: matched, actual_length: el.type === 'password' ? null : String(el.value || '').length });
        })();
        """
    }

    static func hoverRefJS(
        _ refID: String,
        expectedEpoch: Int? = nil,
        expectedLabel: String? = nil
    ) -> String {
        let refExpr = jsonLiteral(refID)
        let epochExpr = expectedEpoch.map(String.init) ?? "null"
        let labelExpr = expectedLabel.map(jsonLiteral) ?? "null"
        return """
        (() => {
          const ref = \(refExpr);
          const expectedEpoch = \(epochExpr);
          const expectedLabel = \(labelExpr);
          const currentEpoch = Number(window.__kestrelSnapshotEpoch || 0);
          if (expectedEpoch !== null && currentEpoch !== expectedEpoch) {
            return JSON.stringify({ ok: false, reason: 'stale_epoch', actual_epoch: currentEpoch });
          }
        \(findRefHelperJS)
          const el = findRefEl(ref);
          if (!el) return JSON.stringify({ ok: false, reason: 'not_found', actual_epoch: currentEpoch });
          const actualLabel = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').trim().replace(/\\s+/g, ' ').slice(0, 72);
          if (expectedLabel && (!actualLabel || !actualLabel.toLowerCase().includes(expectedLabel.toLowerCase()))) {
            return JSON.stringify({ ok: false, reason: 'label_mismatch', actual_label: actualLabel });
          }
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          const r = el.getBoundingClientRect();
          const cx = r.left + r.width / 2;
          const cy = r.top + r.height / 2;
          const opts = { bubbles: true, cancelable: true, clientX: cx, clientY: cy, view: window };
          el.dispatchEvent(new PointerEvent('pointerenter', { bubbles: false, clientX: cx, clientY: cy }));
          el.dispatchEvent(new PointerEvent('pointerover', opts));
          el.dispatchEvent(new MouseEvent('mouseenter', { bubbles: false, clientX: cx, clientY: cy }));
          el.dispatchEvent(new MouseEvent('mouseover', opts));
          el.dispatchEvent(new MouseEvent('mousemove', opts));
          return JSON.stringify({ ok: true, reason: 'hovered', actual_epoch: currentEpoch });
        })();
        """
    }

    static func selectOptionJS(
        _ refID: String,
        value: String?,
        label: String?,
        expectedEpoch: Int? = nil,
        expectedLabel: String? = nil
    ) -> String {
        let refExpr = jsonLiteral(refID)
        let valExpr = value.map(jsonLiteral) ?? "null"
        let lblExpr = label.map(jsonLiteral) ?? "null"
        let epochExpr = expectedEpoch.map(String.init) ?? "null"
        let expLabelExpr = expectedLabel.map(jsonLiteral) ?? "null"
        return """
        (() => {
          const ref = \(refExpr);
          const wantedVal = \(valExpr);
          const wantedLabel = \(lblExpr);
          const expectedEpoch = \(epochExpr);
          const expectedLabel = \(expLabelExpr);
          const currentEpoch = Number(window.__kestrelSnapshotEpoch || 0);
          if (expectedEpoch !== null && currentEpoch !== expectedEpoch) {
            return JSON.stringify({ ok: false, reason: 'stale_epoch', actual_epoch: currentEpoch });
          }
        \(findRefHelperJS)
          const el = findRefEl(ref);
          if (!el) return JSON.stringify({ ok: false, reason: 'not_found', actual_epoch: currentEpoch });
          if (el.tagName !== 'SELECT') return JSON.stringify({ ok: false, reason: 'not_a_select' });
          const actualLabel = (el.getAttribute('aria-label') || el.getAttribute('name') || el.id || '').trim().slice(0, 72);
          if (expectedLabel && (!actualLabel || !actualLabel.toLowerCase().includes(expectedLabel.toLowerCase()))) {
            return JSON.stringify({ ok: false, reason: 'label_mismatch', actual_label: actualLabel });
          }
          if (el.disabled) return JSON.stringify({ ok: false, reason: 'disabled_or_readonly' });
          const opts = Array.from(el.options || []);
          const target = opts.find((o) => {
            if (wantedVal !== null && o.value === wantedVal) return true;
            if (wantedLabel !== null && (o.textContent || '').trim().toLowerCase() === wantedLabel.trim().toLowerCase()) return true;
            return false;
          });
          if (!target) return JSON.stringify({ ok: false, reason: 'option_not_found' });
          if (target.disabled) return JSON.stringify({ ok: false, reason: 'option_disabled' });
          const setter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value')?.set;
          if (setter) setter.call(el, target.value); else el.value = target.value;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return JSON.stringify({ ok: true, reason: 'selected', value: el.value, label: (target.textContent || '').trim(), actual_epoch: currentEpoch });
        })();
        """
    }

    static func pressKeyJS(
        key: String,
        refID: String? = nil,
        expectedEpoch: Int? = nil,
        expectedLabel: String? = nil
    ) -> String {
        let keyExpr = jsonLiteral(key)
        let refExpr = refID.map(jsonLiteral) ?? "null"
        let epochExpr = expectedEpoch.map(String.init) ?? "null"
        let labelExpr = expectedLabel.map(jsonLiteral) ?? "null"
        return """
        (() => {
          const allowed = ['Enter', 'Escape', 'Tab', 'ArrowDown', 'ArrowUp', 'ArrowLeft', 'ArrowRight', ' ', 'Space', 'Backspace', 'Home', 'End', 'PageDown', 'PageUp'];
          const rawKey = \(keyExpr);
          if (!allowed.includes(rawKey)) {
            return JSON.stringify({ ok: false, reason: 'unsupported_key', key: rawKey });
          }
          const key = rawKey === 'Space' ? ' ' : rawKey;
          const ref = \(refExpr);
          const expectedEpoch = \(epochExpr);
          const expectedLabel = \(labelExpr);
          const currentEpoch = Number(window.__kestrelSnapshotEpoch || 0);
          if (expectedEpoch !== null && currentEpoch !== expectedEpoch) {
            return JSON.stringify({ ok: false, reason: 'stale_epoch', actual_epoch: currentEpoch });
          }
        \(findRefHelperJS)
          let el = document.activeElement || document.body;
          if (ref !== null) {
            el = findRefEl(ref);
            if (!el) return JSON.stringify({ ok: false, reason: 'not_found', actual_epoch: currentEpoch });
            const actualLabel = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').trim().replace(/\\s+/g, ' ').slice(0, 72);
            if (expectedLabel && (!actualLabel || !actualLabel.toLowerCase().includes(expectedLabel.toLowerCase()))) {
              return JSON.stringify({ ok: false, reason: 'label_mismatch', actual_label: actualLabel });
            }
            el.focus();
          }
          const codeMap = { ' ': 'Space', Enter: 'Enter', Escape: 'Escape', Tab: 'Tab', ArrowDown: 'ArrowDown', ArrowUp: 'ArrowUp', ArrowLeft: 'ArrowLeft', ArrowRight: 'ArrowRight', Backspace: 'Backspace', Home: 'Home', End: 'End', PageDown: 'PageDown', PageUp: 'PageUp' };
          const evInit = { key, code: codeMap[key] || key, bubbles: true, cancelable: true };
          const notCancelled = el.dispatchEvent(new KeyboardEvent('keydown', evInit));
          if (key === 'Enter' && notCancelled && el.tagName === 'INPUT' && el.form) {
            if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit();
          }
          el.dispatchEvent(new KeyboardEvent('keyup', evInit));
          return JSON.stringify({ ok: true, reason: 'key_pressed', key: rawKey, actual_epoch: currentEpoch });
        })();
        """
    }

    /// Builds a user-initiated Wayback Machine lookup URL for public HTTP(S) pages only.
    static func waybackURL(for rawURL: String) -> String? {
        guard let validated = BookmarksStore.validateHTTPURL(rawURL),
              let parsed = URL(string: validated.normalized),
              let host = parsed.host?.lowercased(),
              host != "localhost",
              host != "127.0.0.1",
              host != "::1",
              !host.hasSuffix(".local") else {
            return nil
        }
        return "https://web.archive.org/web/*/\(validated.normalized)"
    }

    /// Temporarily toggles `document.designMode` for quick text edits/mockups before screenshots.
    static let toggleDesignModeJS = #"""
    (() => {
      const on = document.designMode === 'on';
      document.designMode = on ? 'off' : 'on';
      if (document.body) {
        document.body.style.outline = on ? '' : '2px dashed #68B0A1';
        document.body.style.outlineOffset = on ? '' : '-2px';
      }
      return on ? 'off' : 'on';
    })();
    """#

    /// Toggles Picture-in-Picture on the primary playing/visible `<video>` element.
    static let togglePiPJS = #"""
    (async () => {
      const videos = Array.from(document.querySelectorAll('video'))
        .filter((v) => v.readyState >= 2 && v.videoWidth > 0)
        .sort((a, b) => (b.paused ? 0 : 1) - (a.paused ? 0 : 1) || (b.clientWidth * b.clientHeight) - (a.clientWidth * a.clientHeight));
      const v = videos[0];
      if (!v) return 'no-video';
      try {
        if (typeof v.webkitSetPresentationMode === 'function') {
          const next = v.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture';
          v.webkitSetPresentationMode(next);
          return next;
        }
        if (document.pictureInPictureElement) {
          await document.exitPictureInPicture();
          return 'inline';
        }
        if (typeof v.requestPictureInPicture === 'function') {
          await v.requestPictureInPicture();
          return 'picture-in-picture';
        }
        return 'unsupported';
      } catch (e) {
        return 'error:' + String(e);
      }
    })();
    """#

    /// Client-side plain-text article extractor for strict-CSP Reader Mode.
    static let readerExtractJS = #"""
    (() => {
      const skipTags = new Set(['SCRIPT','STYLE','NOSCRIPT','SVG','NAV','ASIDE','FOOTER','HEADER','FORM','BUTTON']);
      const isHidden = (el) => {
        if (!el || el.getAttribute('aria-hidden') === 'true') return true;
        const cs = getComputedStyle(el);
        return cs.display === 'none' || cs.visibility === 'hidden';
      };
      let root = document.querySelector('article') || document.querySelector('main') || document.body;
      if (!root) return '';
      if (root === document.body) {
        let best = root, bestScore = 0;
        document.querySelectorAll('section, div, main, article').forEach((el) => {
          if (skipTags.has(el.tagName) || isHidden(el)) return;
          const pCount = el.querySelectorAll(':scope > p').length;
          const textLen = (el.innerText || '').length;
          const score = pCount * 120 + Math.min(textLen, 4000) * 0.2;
          if (score > bestScore && textLen > 200) { bestScore = score; best = el; }
        });
        root = best;
      }
      const blocks = [];
      const walk = (node) => {
        if (!node || node.nodeType !== 1 || skipTags.has(node.tagName) || isHidden(node)) return;
        const tag = node.tagName;
        if (tag === 'H2' || tag === 'H3') {
          const t = (node.innerText || '').trim().replace(/\s+/g, ' ');
          if (t.length > 2) blocks.push('## ' + t);
          return;
        }
        if (tag === 'BLOCKQUOTE') {
          const t = (node.innerText || '').trim().replace(/\s+/g, ' ');
          if (t.length > 10) blocks.push('> ' + t);
          return;
        }
        if (tag === 'P' || tag === 'LI') {
          const t = (node.innerText || '').trim().replace(/\s+/g, ' ');
          if (t.length > 18) blocks.push(t);
          return;
        }
        for (const child of node.children) walk(child);
      };
      walk(root);
      if (blocks.length === 0) return '';
      const metaAuthor = document.querySelector('meta[name="author"], [rel="author"]');
      const byline = metaAuthor ? (metaAuthor.getAttribute('content') || metaAuthor.textContent || '').trim() : '';
      const h1 = document.querySelector('h1');
      const title = (h1 ? h1.innerText : document.title || '').trim().replace(/\s+/g, ' ');
      return JSON.stringify({ title, byline, host: location.hostname, blocks: blocks.slice(0, 400) });
    })();
    """#

    /// Dynamic DST-aware timezone override injected in `.page` world at document start
    /// only when a Space configures a validated IANA timezone identifier.
    static func timezoneOverrideJS(identifier: String) -> String {
        let tzExpr = jsonLiteral(identifier)
        return """
        (() => {
          if (location.protocol === 'kestrel:') return;
          const tz = \(tzExpr);
          if (!tz || window.__kestrelTZApplied === tz) return;
          window.__kestrelTZApplied = tz;
          const origResolved = Intl.DateTimeFormat.prototype.resolvedOptions;
          const offsetFmt = (d) => {
            try {
              const parts = new Intl.DateTimeFormat('en-US', { timeZone: tz, timeZoneName: 'shortOffset' }).formatToParts(d);
              const name = parts.find((p) => p.type === 'timeZoneName')?.value || 'GMT';
              if (name === 'GMT' || name === 'UTC') return 0;
              const m = name.match(/GMT([+-])(\\d{1,2})(?::(\\d{2}))?/);
              if (!m) return null;
              const sign = m[1] === '+' ? -1 : 1;
              return sign * (parseInt(m[2], 10) * 60 + parseInt(m[3] || '0', 10));
            } catch (_) { return null; }
          };
          const OrigDTF = Intl.DateTimeFormat;
          const WrappedDTF = function(locales, options) {
            const opts = options ? Object.assign({}, options) : {};
            if (!opts.timeZone) opts.timeZone = tz;
            return new OrigDTF(locales, opts);
          };
          WrappedDTF.prototype = OrigDTF.prototype;
          WrappedDTF.supportedLocalesOf = OrigDTF.supportedLocalesOf.bind(OrigDTF);
          Object.defineProperty(Intl, 'DateTimeFormat', { value: WrappedDTF, configurable: true, writable: true });
          Intl.DateTimeFormat.prototype.resolvedOptions = function() {
            const res = origResolved.call(this);
            if (!res.timeZone) res.timeZone = tz;
            return res;
          };
          const origGetOffset = Date.prototype.getTimezoneOffset;
          Date.prototype.getTimezoneOffset = function() {
            const off = offsetFmt(this);
            return off !== null ? off : origGetOffset.call(this);
          };
        })();
        """
    }

    /// Runtime-gated WebAuthn capability shim injected ONLY when the running binary lacks
    /// Apple's restricted `com.apple.developer.web-browser.public-key-credential` entitlement.
    ///
    /// On macOS 15+, unentitled WKWebView reports `isUserVerifyingPlatformAuthenticatorAvailable() === false`
    /// while `PublicKeyCredential.getClientCapabilities()` falsely reports `passkeyPlatformAuthenticator: true`,
    /// causing sites like Google Sign-In to stall on "Your device will ask for your fingerprint...".
    /// This shim aligns `getClientCapabilities()` with actual runtime support and notifies Kestrel UI
    /// (without touching challenges/credentials) if a page still invokes `navigator.credentials.{get,create}`.
    static let passkeyCapabilityShimJS = #"""
    (() => {
      if (location.protocol !== 'https:' || window.__kestrelPasskeyShim) return;
      window.__kestrelPasskeyShim = true;
      let lastHintAt = 0;
      const notifyUnavailable = (operation, errName) => {
        const now = Date.now();
        if (now - lastHintAt < 15000) return;
        lastHintAt = now;
        try {
          window.webkit?.messageHandlers?.kestrel?.postMessage({
            type: 'passkeyUnavailable',
            operation: operation === 'create' ? 'create' : 'get',
            errorName: typeof errName === 'string' ? errName.slice(0, 48) : 'NotAllowedError'
          });
        } catch (_) {}
      };

      if (typeof PublicKeyCredential === 'function' && typeof PublicKeyCredential.getClientCapabilities === 'function') {
        try {
          Object.defineProperty(PublicKeyCredential, 'getClientCapabilities', {
            configurable: true,
            writable: true,
            value: async function getClientCapabilities() {
              return {
                conditionalCreate: false,
                conditionalGet: false,
                hybridTransport: false,
                passkeyPlatformAuthenticator: false,
                relatedOrigins: false,
                userVerifyingPlatformAuthenticator: false
              };
            }
          });
        } catch (_) {}
      }

      const creds = navigator.credentials;
      if (!creds) return;
      const wrap = (methodName) => {
        const orig = creds[methodName];
        if (typeof orig !== 'function') return;
        try {
          Object.defineProperty(creds, methodName, {
            configurable: true,
            writable: true,
            value: function(options) {
              const p = orig.apply(this, arguments);
              if (options && typeof options === 'object' && options.publicKey && p && typeof p.then === 'function') {
                return p.catch((err) => {
                  const name = err && typeof err.name === 'string' ? err.name : '';
                  if (name === 'NotAllowedError' || name === 'SecurityError' || name === 'NotSupportedError') {
                    notifyUnavailable(methodName, name);
                  }
                  throw err;
                });
              }
              return p;
            }
          });
        } catch (_) {}
      };
      wrap('get');
      wrap('create');
    })();
    """#
}
