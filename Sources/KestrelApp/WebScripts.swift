import Foundation

/// Injected scripts running inside isolated WKContentWorld where possible.
enum KestrelWebScripts {
    /// W3C WebMCP imperative client runtime (document.modelContext.registerTool).
    /// Deliberately skips deprecated declarative HTML form attributes (W3C PR #338).
    static let webMCPBridgeJS = #"""
    (() => {
      'use strict';
      if (window.document && window.document.modelContext) return;
      const registry = new Map();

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
        registry.set(def.name, {
          name: def.name,
          description: String(def.description || ''),
          inputSchema: def.inputSchema || { type: 'object' },
          outputSchema: def.outputSchema || null,
          origin: location.origin,
          execute: def.execute
        });
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kestrelWebMCP) {
          window.webkit.messageHandlers.kestrelWebMCP.postMessage({
            type: 'register',
            tool: { name: def.name, description: String(def.description || ''), origin: location.origin }
          });
        }
      }

      function listTools() {
        return Array.from(registry.values()).map(({ name, description, inputSchema, outputSchema, origin }) => ({
          name, description, inputSchema, outputSchema, origin
        }));
      }

      async function invokeTool(name, input) {
        const entry = registry.get(name);
        if (!entry) throw new Error('WebMCP tool not found: ' + name);
        const result = await entry.execute(input || {});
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

      const api = Object.freeze({ registerTool, listTools, invokeTool });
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
            const cs = getComputedStyle(el);
            return cs.visibility !== 'hidden' && cs.display !== 'none' && cs.opacity !== '0';
          };
          const epoch = Number(window.__kestrelSnapshotEpoch || 0) + 1;
          window.__kestrelSnapshotEpoch = epoch;
          const prevMap = (window.__kestrelSnapshotCache && diffFromEpoch !== null)
            ? (window.__kestrelSnapshotCache[diffFromEpoch] || null)
            : null;
          const q = query ? query.toLowerCase() : null;
          const all = [];
          const selector = 'a,button,input,select,textarea,[role="button"],[role="link"]';
          document.querySelectorAll('[data-kestrel-ref]').forEach((el) => el.removeAttribute('data-kestrel-ref'));
          document.querySelectorAll(selector).forEach((el) => {
            if (skip.has(el.tagName) || !isVisible(el)) return;
            const label = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('name') || '').trim().replace(/\\s+/g, ' ').slice(0, 72);
            if (!label) return;
            if (q && !label.toLowerCase().includes(q)) return;
            all.push({ el, label, role: el.getAttribute('role') || el.tagName.toLowerCase() });
          });
          const total = all.length;
          const slice = all.slice(offset, offset + limit);
          const items = [];
          const currMap = {};
          slice.forEach((entry, i) => {
            const ref = '@e' + (offset + i + 1);
            entry.el.setAttribute('data-kestrel-ref', ref);
            const sig = `${entry.role}|${entry.label}`;
            currMap[ref] = sig;
            if (prevMap && prevMap[ref] === sig) return;
            items.push(`${ref} ${entry.role} "${entry.label}"`);
          });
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
        await new Promise((r) => setTimeout(r, 450));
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

    /// Iterative DOM-to-Markdown extractor stripping scripts, styles, SVGs, and ARIA noise.
    /// Avoids recursion so deeply nested SPAs never blow the JS call stack.
    static let extractMarkdownJS = #"""
    (() => {
      const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'CANVAS', 'IFRAME']);
      const blocks = new Set(['P', 'DIV', 'SECTION', 'ARTICLE', 'HEADER', 'FOOTER', 'MAIN', 'UL', 'OL', 'LI', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'BLOCKQUOTE', 'PRE', 'TR', 'TABLE']);
      const out = [];
      const stack = [{ node: document.body || document.documentElement, exit: false }];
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
        if (skip.has(tag) || node.getAttribute('aria-hidden') === 'true') continue;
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

    /// Lightweight console capture bridge forwarding warnings/errors to Agent Drawer Diagnostics.
    static let consoleCaptureJS = #"""
    (() => {
      if (location.protocol === 'kestrel:' || window.__kestrelConsoleHooked) return;
      window.__kestrelConsoleHooked = true;
      ['warn', 'error'].forEach((lvl) => {
        const orig = console[lvl];
        console[lvl] = function(...args) {
          try {
            const msg = args.map((a) => (typeof a === 'string' ? a : JSON.stringify(a))).join(' ').slice(0, 240);
            window.webkit?.messageHandlers?.kestrel?.postMessage({ type: 'consoleLog', level: lvl, message: msg, source: location.host });
          } catch (_) {}
          return orig && orig.apply(console, args);
        };
      });
    })();
    """#

    /// Status-only fetch/XHR capture bridge feeding Agent Drawer Diagnostics and post-action
    /// verification deltas. Never reads or forwards headers, cookies, or request/response bodies.
    static let networkCaptureJS = #"""
    (() => {
      if (location.protocol === 'kestrel:' || window.__kestrelNetworkHooked) return;
      window.__kestrelNetworkHooked = true;
      const post = (rawUrl, method, status, source) => {
        try {
          const u = new URL(String(rawUrl || ''), location.href);
          if (u.protocol !== 'http:' && u.protocol !== 'https:') return;
          u.username = '';
          u.password = '';
          u.search = '';
          u.hash = '';
          const m = String(method || 'GET').toUpperCase().slice(0, 12);
          const s = String(status || 'network_error').slice(0, 24);
          window.webkit?.messageHandlers?.kestrel?.postMessage({
            type: 'networkEvent',
            url: u.toString().slice(0, 512),
            method: m,
            status: s,
            source
          });
        } catch (_) {}
      };
      if (typeof window.fetch === 'function') {
        const origFetch = window.fetch;
        window.fetch = function(input, init) {
          const rawUrl = (typeof input === 'string' || input instanceof URL) ? String(input) : (input && input.url ? String(input.url) : '');
          const method = (init && init.method) || (input && typeof input === 'object' && input.method) || 'GET';
          return origFetch.apply(this, arguments).then(
            (res) => { post(res && res.url ? res.url : rawUrl, method, res ? res.status : 'network_error', 'fetch'); return res; },
            (err) => { post(rawUrl, method, err && err.name === 'AbortError' ? 'aborted' : 'network_error', 'fetch'); throw err; }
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
              post(this.responseURL || info.url, info.method, st, 'xhr');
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

    static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arr = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return "\(arr)[0]"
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
          const el = Array.from(document.querySelectorAll('[data-kestrel-ref]'))
            .find((node) => node.getAttribute('data-kestrel-ref') === ref);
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
          if (!force && typeof document.elementFromPoint === 'function') {
            let top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
            while (top && top !== el && !el.contains(top)) {
              const cs = getComputedStyle(top);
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
          const el = Array.from(document.querySelectorAll('[data-kestrel-ref]'))
            .find((node) => node.getAttribute('data-kestrel-ref') === ref);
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
          if (el.isContentEditable) {
            if (document.activeElement !== el) {
              return JSON.stringify({ ok: false, reason: 'focus_failed' });
            }
            document.execCommand('selectAll', false, null);
            document.execCommand('insertText', false, val);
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
}
