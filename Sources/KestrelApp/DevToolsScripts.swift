import Foundation

/// Lightweight, on-demand scripts for Kestrel's native DevTools panel.
/// DOM picker, inspection, resource timing, and storage scripts execute inside the isolated
/// `WKContentWorld.world(name: "kestrel-devtools")` so page scripts cannot hijack or observe them.
/// Only the Console REPL and lazy console hook attach to `.page` while DevTools is open.
enum DevToolsScripts {
    /// Starts or stops the rAF-throttled element picker with a single pre-allocated box overlay.
    /// Posts `{ type: 'devtoolsPicked', payload: <DevToolsInspectedElement JSON> }` on click.
    static let startPickerJS = #"""
    (() => {
      if (window.__kestrelPickerActive) {
        window.__kestrelStopPicker && window.__kestrelStopPicker();
        return 'stopped';
      }
      window.__kestrelPickerActive = true;
      window.__kestrelDTNodes = window.__kestrelDTNodes || new Map();
      window.__kestrelDTNodeIds = window.__kestrelDTNodeIds || new WeakMap();
      window.__kestrelDTNextId = window.__kestrelDTNextId || 1;

      const host = document.createElement('div');
      host.setAttribute('data-kestrel-devtools', '1');
      host.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';

      const marginBox = document.createElement('div');
      marginBox.style.cssText = 'position:fixed;pointer-events:none;background:rgba(218,162,74,0.22);will-change:transform,width,height;display:none;';

      const contentBox = document.createElement('div');
      contentBox.style.cssText = 'position:fixed;pointer-events:none;background:rgba(31,75,67,0.26);outline:1.5px solid #1F4B43;will-change:transform,width,height;display:none;';

      const tip = document.createElement('div');
      tip.style.cssText = 'position:fixed;pointer-events:none;font:11px/1.35 ui-monospace,SFMono-Regular,Menlo,monospace;background:#17181A;color:#ECEBE7;padding:3px 7px;border-radius:4px;white-space:nowrap;max-width:340px;overflow:hidden;text-overflow:ellipsis;box-shadow:0 2px 8px rgba(0,0,0,0.28);display:none;';

      host.appendChild(marginBox);
      host.appendChild(contentBox);
      host.appendChild(tip);
      (document.documentElement || document.body).appendChild(host);

      const num = (v) => parseFloat(v) || 0;
      let rafId = null;
      let lastX = 0;
      let lastY = 0;
      let currentTarget = null;

      const updateHighlight = (el) => {
        if (!el || el === host || host.contains(el) || el.nodeType !== 1) {
          marginBox.style.display = 'none';
          contentBox.style.display = 'none';
          tip.style.display = 'none';
          return;
        }
        const r = el.getBoundingClientRect();
        const cs = getComputedStyle(el);
        const mt = num(cs.marginTop), mr = num(cs.marginRight), mb = num(cs.marginBottom), ml = num(cs.marginLeft);
        marginBox.style.display = 'block';
        marginBox.style.transform = `translate3d(${r.left - ml}px,${r.top - mt}px,0)`;
        marginBox.style.width = Math.max(0, r.width + ml + mr) + 'px';
        marginBox.style.height = Math.max(0, r.height + mt + mb) + 'px';

        contentBox.style.display = 'block';
        contentBox.style.transform = `translate3d(${r.left}px,${r.top}px,0)`;
        contentBox.style.width = Math.max(0, r.width) + 'px';
        contentBox.style.height = Math.max(0, r.height) + 'px';

        const tag = el.tagName.toLowerCase();
        const idPart = el.id ? '#' + el.id : '';
        const clsList = typeof el.className === 'string' ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 2) : [];
        const clsPart = clsList.length ? '.' + clsList.join('.') : '';
        tip.textContent = `${tag}${idPart}${clsPart}  ${Math.round(r.width)}×${Math.round(r.height)}`;
        tip.style.display = 'block';
        const tipY = r.top > 28 ? r.top - 24 : Math.min(window.innerHeight - 26, r.bottom + 6);
        const tipX = Math.max(6, Math.min(window.innerWidth - 220, r.left));
        tip.style.transform = `translate3d(${tipX}px,${tipY}px,0)`;
      };

      const onMove = (e) => {
        lastX = e.clientX;
        lastY = e.clientY;
        if (rafId) return;
        rafId = requestAnimationFrame(() => {
          rafId = null;
          const el = document.elementFromPoint(lastX, lastY);
          currentTarget = el;
          updateHighlight(el);
        });
      };

      const onClick = (e) => {
        e.preventDefault();
        e.stopPropagation();
        const el = currentTarget || document.elementFromPoint(e.clientX, e.clientY);
        const x = Math.round(e.clientX);
        const y = Math.round(e.clientY);
        cleanup();
        if (el && window.webkit?.messageHandlers?.kestrel) {
          window.webkit.messageHandlers.kestrel.postMessage({
            type: 'devtoolsPickCoords',
            x,
            y
          });
        }
      };

      const onKey = (e) => {
        if (e.key === 'Escape') {
          e.preventDefault();
          cleanup();
          if (window.webkit?.messageHandlers?.kestrel) {
            window.webkit.messageHandlers.kestrel.postMessage({ type: 'devtoolsPickerCancelled' });
          }
        }
      };

      const cleanup = () => {
        if (rafId) cancelAnimationFrame(rafId);
        document.removeEventListener('pointermove', onMove, true);
        document.removeEventListener('click', onClick, true);
        document.removeEventListener('keydown', onKey, true);
        host.remove();
        window.__kestrelPickerActive = false;
        window.__kestrelStopPicker = null;
      };

      window.__kestrelStopPicker = cleanup;
      document.addEventListener('pointermove', onMove, true);
      document.addEventListener('click', onClick, true);
      document.addEventListener('keydown', onKey, true);
      return 'started';
    })();
    """#

    static let stopPickerJS = #"""
    (() => {
      if (window.__kestrelStopPicker) {
        window.__kestrelStopPicker();
        return 'stopped';
      }
      return 'idle';
    })();
    """#

    /// Brief flash highlight for a node selected inside the Elements tree.
    static func highlightNodeJS(nodeId: Int) -> String {
        """
        (() => {
          const prev = document.getElementById('__kestrel_dt_flash');
          if (prev) prev.remove();
          const map = window.__kestrelDTNodes;
          const el = map ? map.get(\(nodeId)) : null;
          if (!el || !el.isConnected) return false;
          const r = el.getBoundingClientRect();
          const box = document.createElement('div');
          box.id = '__kestrel_dt_flash';
          box.style.cssText = `position:fixed;left:${r.left}px;top:${r.top}px;width:${r.width}px;height:${r.height}px;background:rgba(31,75,67,0.22);outline:1.5px solid #1F4B43;pointer-events:none;z-index:2147483646;transition:opacity 0.25s ease;`;
          (document.documentElement || document.body).appendChild(box);
          setTimeout(() => { box.style.opacity = '0'; setTimeout(() => box.remove(), 260); }, 650);
          return true;
        })();
        """
    }

    static func scrollIntoViewJS(nodeId: Int) -> String {
        """
        (() => {
          const el = window.__kestrelDTNodes?.get(\(nodeId));
          if (!el || !el.isConnected) return false;
          el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'nearest' });
          return true;
        })();
        """
    }

    static func hideNodeJS(nodeId: Int) -> String {
        """
        (() => {
          const el = window.__kestrelDTNodes?.get(\(nodeId));
          if (!el || !el.isConnected || el === document.body || el === document.documentElement) return null;
          el.style.setProperty('display', 'none', 'important');
          const idPart = el.id ? '#' + el.id : '';
          const cls = typeof el.className === 'string' ? el.className.trim().split(/\\s+/).filter(Boolean).slice(0, 2) : [];
          const sel = idPart || (el.tagName.toLowerCase() + (cls.length ? '.' + cls.join('.') : ''));
          return location.hostname ? (location.hostname + '##' + sel) : sel;
        })();
        """
    }

    /// Inspects an element by viewport coordinates `(x, y)` or by cached `nodeId`.
    /// Returns a compact JSON payload matching `DevToolsInspectedElement`.
    static func inspectJS(x: Int? = nil, y: Int? = nil, nodeId: Int? = nil, includeAllStyles: Bool = false) -> String {
        let modeCode: String
        if let nodeId {
            modeCode = "const target = map.get(\(nodeId)) || document.body || document.documentElement;"
        } else if let x, let y {
            modeCode = "const target = document.elementFromPoint(\(x), \(y)) || document.body || document.documentElement;"
        } else {
            modeCode = "const target = document.body || document.documentElement;"
        }
        let allFlag = includeAllStyles ? "true" : "false"
        return """
        (() => {
          const map = window.__kestrelDTNodes = window.__kestrelDTNodes || new Map();
          const ids = window.__kestrelDTNodeIds = window.__kestrelDTNodeIds || new WeakMap();
          if (!window.__kestrelDTNextId) window.__kestrelDTNextId = 1;
          const getNodeId = (el) => {
            if (!el) return 0;
            if (ids.has(el)) return ids.get(el);
            const id = window.__kestrelDTNextId++;
            ids.set(el, id);
            map.set(id, el);
            if (map.size > 400) {
              const firstKey = map.keys().next().value;
              map.delete(firstKey);
            }
            return id;
          };
          const num = (v) => parseFloat(v) || 0;
          const classesOf = (el) => {
            if (!el || typeof el.className !== 'string') return [];
            return el.className.trim().split(/\\s+/).filter(Boolean).slice(0, 8);
          };
          const cssSelector = (el) => {
            if (!el || el.nodeType !== 1) return '';
            if (el.id) return '#' + CSS.escape(el.id);
            const parts = [];
            let cur = el;
            while (cur && cur.nodeType === 1 && cur !== document.documentElement && parts.length < 5) {
              let seg = cur.tagName.toLowerCase();
              if (cur.id) { parts.unshift('#' + CSS.escape(cur.id)); break; }
              const cls = classesOf(cur).slice(0, 2).map((c) => '.' + CSS.escape(c)).join('');
              seg += cls;
              const parent = cur.parentElement;
              if (parent && parent.children.length > 1) {
                const same = Array.from(parent.children).filter((ch) => ch.tagName === cur.tagName);
                if (same.length > 1) seg += `:nth-of-type(${same.indexOf(cur) + 1})`;
              }
              parts.unshift(seg);
              cur = parent;
            }
            return parts.join(' > ');
          };
          const opaqueTextTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT']);
          const containerTags = new Set(['HTML', 'BODY', 'HEAD', 'SCRIPT', 'STYLE', 'NOSCRIPT']);
          const summarize = (el, depth, selected) => {
            let text = '';
            if (el.children.length === 0 && !opaqueTextTags.has(el.tagName)) {
              text = (el.textContent || '').trim().replace(/\\s+/g, ' ').slice(0, 48);
            }
            return {
              nodeId: getNodeId(el),
              tag: el.tagName.toLowerCase(),
              id: el.id || '',
              classes: classesOf(el).slice(0, 3),
              textPreview: text,
              childCount: el.children.length,
              depth,
              selector: cssSelector(el),
              isSelected: Boolean(selected)
            };
          };

          \(modeCode)
          if (!target || target.nodeType !== 1) {
            return JSON.stringify({
              found: false, nodeId: null, tag: '', id: '', classes: [], selector: '',
              outerHTMLPreview: '', textPreview: '', role: '', accessibleName: '', kestrelRef: '',
              attributes: [],
              box: { width:0,height:0,marginTop:0,marginRight:0,marginBottom:0,marginLeft:0,borderTop:0,borderRight:0,borderBottom:0,borderLeft:0,paddingTop:0,paddingRight:0,paddingBottom:0,paddingLeft:0 },
              styles: [], tree: [], breadcrumbs: []
            });
          }

          const selectedId = getNodeId(target);
          const rect = target.getBoundingClientRect();
          const cs = getComputedStyle(target);
          const whitelist = [
            'display','position','top','right','bottom','left','z-index','overflow',
            'box-sizing','width','height','min-width','max-width','min-height','max-height',
            'flex-direction','flex-wrap','justify-content','align-items','gap',
            'grid-template-columns','grid-template-rows',
            'margin','padding','border-width','border-radius',
            'color','background-color','opacity',
            'font-family','font-size','font-weight','line-height','letter-spacing','text-align',
            'pointer-events','cursor','visibility','transform'
          ];
          const styles = [];
          if (\(allFlag)) {
            for (let i = 0; i < Math.min(cs.length, 260); i++) {
              const p = cs[i];
              const v = cs.getPropertyValue(p);
              if (v && v !== 'none' && v !== 'normal' && v !== 'auto') {
                styles.push({ property: p, value: v.slice(0, 120) });
              }
            }
          } else {
            for (const p of whitelist) {
              const v = cs.getPropertyValue(p);
              if (v !== '' && v !== 'none' && v !== 'normal' && v !== 'auto') {
                styles.push({ property: p, value: v.slice(0, 120) });
              }
            }
          }

          const attrs = [];
          for (let i = 0; i < Math.min(target.attributes.length, 24); i++) {
            const a = target.attributes[i];
            if (a.name === 'data-kestrel-devtools') continue;
            attrs.push({ name: a.name, value: String(a.value || '').slice(0, 160) });
          }

          // Compact local tree slice: ancestors -> selected -> direct children (capped at 48)
          const ancestors = [];
          let cur = target.parentElement;
          while (cur && cur.nodeType === 1 && ancestors.length < 8) {
            ancestors.unshift(cur);
            cur = cur.parentElement;
          }
          const tree = [];
          ancestors.forEach((a, idx) => tree.push(summarize(a, idx, false)));
          const selDepth = ancestors.length;
          tree.push(summarize(target, selDepth, true));
          const children = Array.from(target.children).slice(0, 48);
          for (const ch of children) {
            if (ch.hasAttribute && ch.hasAttribute('data-kestrel-devtools')) continue;
            tree.push(summarize(ch, selDepth + 1, false));
          }

          const breadcrumbs = ancestors.slice(-4).concat([target]).map((el) => {
            const cls = classesOf(el).slice(0, 1);
            return el.tagName.toLowerCase() + (el.id ? '#' + el.id : (cls.length ? '.' + cls[0] : ''));
          });

          const rawHTML = target.outerHTML || '';
          const outerHTMLPreview = rawHTML.length > 2400 ? rawHTML.slice(0, 2400) + '…' : rawHTML;

          return JSON.stringify({
            found: true,
            nodeId: selectedId,
            tag: target.tagName.toLowerCase(),
            id: target.id || '',
            classes: classesOf(target),
            selector: cssSelector(target),
            outerHTMLPreview,
            textPreview: opaqueTextTags.has(target.tagName) ? '' : (target.textContent || '').trim().replace(/\\s+/g, ' ').slice(0, 180),
            role: target.getAttribute('role') || target.tagName.toLowerCase(),
            accessibleName: (target.getAttribute('aria-label') || target.getAttribute('alt') || target.getAttribute('title') || (containerTags.has(target.tagName) ? '' : (target.textContent || ''))).trim().replace(/\\s+/g, ' ').slice(0, 96),
            kestrelRef: target.getAttribute('data-kestrel-ref') || '',
            attributes: attrs,
            box: {
              width: Math.round(rect.width * 10) / 10,
              height: Math.round(rect.height * 10) / 10,
              marginTop: num(cs.marginTop), marginRight: num(cs.marginRight),
              marginBottom: num(cs.marginBottom), marginLeft: num(cs.marginLeft),
              borderTop: num(cs.borderTopWidth), borderRight: num(cs.borderRightWidth),
              borderBottom: num(cs.borderBottomWidth), borderLeft: num(cs.borderLeftWidth),
              paddingTop: num(cs.paddingTop), paddingRight: num(cs.paddingRight),
              paddingBottom: num(cs.paddingBottom), paddingLeft: num(cs.paddingLeft)
            },
            styles,
            tree,
            breadcrumbs
          });
        })();
        """
    }

    /// On-demand lazy hook for console.log/info/debug & uncaught errors while DevTools is open.
    /// Zero IPC cost when DevTools is closed.
    static let attachVerboseConsoleJS = #"""
    (() => {
      if (location.protocol === 'kestrel:' || window.__kestrelDTConsoleHooked) return 'already';
      window.__kestrelDTConsoleHooked = true;
      const origs = {};
      const fmt = (args) => args.map((a) => {
        if (typeof a === 'string') return a;
        if (a instanceof Error) return a.name + ': ' + a.message;
        try { return JSON.stringify(a); } catch (_) { return String(a); }
      }).join(' ').slice(0, 400);
      ['log', 'info', 'debug'].forEach((lvl) => {
        origs[lvl] = console[lvl];
        console[lvl] = function(...args) {
          try {
            window.webkit?.messageHandlers?.kestrel?.postMessage({
              type: 'consoleLog', level: lvl, message: fmt(args), source: location.host
            });
          } catch (_) {}
          return origs[lvl] && origs[lvl].apply(console, args);
        };
      });
      const onErr = (e) => {
        try {
          const loc = e.filename ? (e.filename.split('/').pop() + ':' + (e.lineno || 0)) : location.host;
          window.webkit?.messageHandlers?.kestrel?.postMessage({
            type: 'consoleLog', level: 'error', message: String(e.message || e.error || 'Error').slice(0, 400), source: loc
          });
        } catch (_) {}
      };
      const onRej = (e) => {
        try {
          const r = e.reason;
          const msg = r instanceof Error ? (r.name + ': ' + r.message) : String(r);
          window.webkit?.messageHandlers?.kestrel?.postMessage({
            type: 'consoleLog', level: 'error', message: ('Unhandled Promise: ' + msg).slice(0, 400), source: location.host
          });
        } catch (_) {}
      };
      window.addEventListener('error', onErr);
      window.addEventListener('unhandledrejection', onRej);
      window.__kestrelDetachDTConsole = () => {
        ['log', 'info', 'debug'].forEach((lvl) => {
          if (origs[lvl]) console[lvl] = origs[lvl];
        });
        window.removeEventListener('error', onErr);
        window.removeEventListener('unhandledrejection', onRej);
        window.__kestrelDTConsoleHooked = false;
        window.__kestrelDetachDTConsole = null;
      };
      return 'attached';
    })();
    """#

    static let detachVerboseConsoleJS = #"""
    (() => {
      if (window.__kestrelDetachDTConsole) {
        window.__kestrelDetachDTConsole();
        return 'detached';
      }
      return 'idle';
    })();
    """#

    /// Safely evaluates a JS expression in `.page` world with circular-safe preview serialization.
    static func evalConsoleExpressionJS(_ expression: String) -> String {
        let exprLiteral = KestrelWebScripts.jsonLiteral(expression)
        return """
        (() => {
          const src = \(exprLiteral);
          const serialize = (val) => {
            if (val === undefined) return 'undefined';
            if (val === null) return 'null';
            if (typeof val === 'string') return JSON.stringify(val);
            if (typeof val === 'bigint') return val.toString() + 'n';
            if (typeof val === 'symbol') return val.toString();
            if (typeof val === 'function') return '[Function ' + (val.name || 'anonymous') + ']';
            if (val instanceof Error) return val.name + ': ' + val.message;
            if (val instanceof Element) {
              const id = val.id ? '#' + val.id : '';
              const cls = typeof val.className === 'string' && val.className.trim() ? '.' + val.className.trim().split(/\\s+/).slice(0,2).join('.') : '';
              return '<' + val.tagName.toLowerCase() + id + cls + '>';
            }
            const seen = new WeakSet();
            try {
              const out = JSON.stringify(val, (k, v) => {
                if (typeof v === 'bigint') return v.toString() + 'n';
                if (v && typeof v === 'object') {
                  if (seen.has(v)) return '[Circular]';
                  seen.add(v);
                }
                return v;
              }, 2);
              return out && out.length > 2000 ? out.slice(0, 2000) + '…' : String(out);
            } catch (_) {
              return String(val);
            }
          };
          try {
            const res = (0, eval)(src);
            if (res && typeof res.then === 'function') {
              return JSON.stringify({ ok: true, value: 'Promise { <pending> }', isError: false });
            }
            return JSON.stringify({ ok: true, value: serialize(res), isError: false });
          } catch (e) {
            return JSON.stringify({ ok: false, value: (e && e.name ? e.name + ': ' + e.message : String(e)), isError: true });
          }
        })();
        """
    }

    /// Zero-overhead snapshot using WebKit's native Resource Timing API (`performance.getEntriesByType('resource')`).
    static let resourceSnapshotJS = #"""
    (() => {
      try {
        const entries = (performance.getEntriesByType ? performance.getEntriesByType('resource') : []) || [];
        const sliced = entries.slice(-200).map((e) => {
          let name = e.name || '';
          try {
            const u = new URL(e.name);
            const last = u.pathname.split('/').filter(Boolean).pop();
            name = last || u.host || e.name;
          } catch (_) {}
          const status = (typeof e.responseStatus === 'number' && e.responseStatus > 0) ? String(e.responseStatus) : '—';
          return {
            url: String(e.name || '').slice(0, 512),
            name: String(name).slice(0, 64),
            type: String(e.initiatorType || 'other'),
            method: 'GET',
            status,
            startTimeMs: Math.round((e.startTime || 0) * 10) / 10,
            durationMs: Math.round((e.duration || 0) * 10) / 10,
            transferBytes: Math.max(0, Math.round(e.transferSize || 0)),
            decodedBytes: Math.max(0, Math.round(e.decodedBodySize || 0)),
            blocked: false,
            rule: ''
          };
        });
        return JSON.stringify(sliced);
      } catch (_) {
        return '[]';
      }
    })();
    """#

    /// Compact page metrics & storage metadata (cookie names only — values stay hidden).
    static let pageSnapshotJS = #"""
    (() => {
      const readStore = (s) => {
        const out = [];
        try {
          for (let i = 0; i < Math.min(s.length, 60); i++) {
            const k = s.key(i);
            const v = s.getItem(k) || '';
            out.push({ key: String(k).slice(0, 80), length: v.length, preview: v.length > 80 ? v.slice(0, 80) + '…' : v });
          }
        } catch (_) {}
        return out;
      };
      const cookieNames = [];
      try {
        if (document.cookie) {
          document.cookie.split(';').slice(0, 60).forEach((part) => {
            const eq = part.indexOf('=');
            const name = (eq >= 0 ? part.slice(0, eq) : part).trim();
            if (name) cookieNames.push(name);
          });
        }
      } catch (_) {}
      let loadMs = 0;
      try {
        const nav = performance.getEntriesByType('navigation')?.[0];
        if (nav && nav.loadEventEnd > 0) loadMs = Math.round(nav.loadEventEnd);
        else if (nav && nav.domContentLoadedEventEnd > 0) loadMs = Math.round(nav.domContentLoadedEventEnd);
      } catch (_) {}
      return JSON.stringify({
        url: location.href,
        title: document.title || '',
        viewportWidth: window.innerWidth || 0,
        viewportHeight: window.innerHeight || 0,
        devicePixelRatio: Math.round((window.devicePixelRatio || 1) * 100) / 100,
        domNodes: document.getElementsByTagName('*').length,
        scriptCount: document.scripts ? document.scripts.length : 0,
        styleCount: document.styleSheets ? document.styleSheets.length : 0,
        imageCount: document.images ? document.images.length : 0,
        loadTimeMs: loadMs,
        readyState: document.readyState || '',
        localStorage: readStore(window.localStorage),
        sessionStorage: readStore(window.sessionStorage),
        cookieNames
      });
    })();
    """#

    /// Bounded HTML source snapshot (max 256 KB) for lightweight View Source.
    static let viewSourceJS = #"""
    (() => {
      const dt = document.doctype;
      const prefix = dt ? `<!DOCTYPE ${dt.name}>\n` : '';
      const raw = prefix + (document.documentElement ? document.documentElement.outerHTML : '');
      return raw.length > 262144 ? raw.slice(0, 262144) + '\n<!-- truncated at 256 KB -->' : raw;
    })();
    """#
}
