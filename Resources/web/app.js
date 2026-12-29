(() => {
  'use strict';

  const hasNativeBridge = Boolean(
    window.webkit &&
    window.webkit.messageHandlers &&
    window.webkit.messageHandlers.kestrel
  );

  const SHORTCUTS_KEY = 'kestrel_ntp_shortcuts_v1';
  const DEFAULT_SHORTCUTS = [
    { name: 'GitHub', url: 'https://github.com', builtin: true },
    { name: 'Hacker News', url: 'https://news.ycombinator.com', builtin: true },
    { name: 'YouTube', url: 'https://www.youtube.com', builtin: true },
    { name: 'WebKit Docs', url: 'https://developer.apple.com/documentation/webkit', builtin: true },
    { name: 'AdBlock Tester', url: 'https://d3ward.github.io/toolz/adblock', builtin: true }
  ];

  // Sample fallback strictly for standalone preview outside Kestrel.app (disclosed in UI).
  const state = {
    view: 'home',
    isPrivate: false,
    isDefaultBrowser: false,
    favicons: {},
    passwords: [],
    searchEngine: {
      preset: 'duckduckgo',
      customTemplate: '',
      displayName: 'DuckDuckGo',
      presets: [
        { id: 'duckduckgo', name: 'DuckDuckGo', template: 'https://duckduckgo.com/?q=%s' },
        { id: 'brave', name: 'Brave Search', template: 'https://search.brave.com/search?q=%s' },
        { id: 'kagi', name: 'Kagi', template: 'https://kagi.com/search?q=%s' },
        { id: 'startpage', name: 'Startpage', template: 'https://www.startpage.com/sp/search?query=%s' },
        { id: 'google', name: 'Google', template: 'https://www.google.com/search?q=%s' },
        { id: 'custom', name: 'Custom', template: '' }
      ]
    },
    policy: 'readonly',
    activeSpace: 'Personal',
    activeAgents: 0,
    shieldStats: {
      raw_rule_count: 118,
      compiled_rule_count: 96,
      skipped_rule_count: 22,
      slot_count: 1,
      max_capacity: 750000,
      blocked_requests: 0,
      avg_lookup_us: 4.8
    },
    spaces: [
      { id: 'personal', name: 'Personal', storeId: 'store-personal', tabs: 2, hibernated: 0, policy: 'Read-only', detail: 'Separate logins, cookies, and browsing data for everyday use.' },
      { id: 'work', name: 'Work', storeId: 'store-work', tabs: 1, hibernated: 0, policy: 'Trusted', detail: 'Keeps work accounts signed in separately from personal sites.' },
      { id: 'agent', name: 'Agent Sandbox', storeId: 'ephemeral', tabs: 0, hibernated: 0, policy: 'Strict', detail: 'Temporary session that clears itself when closed.' }
    ],
    audit: [
      { id: 'a1', action: 'shield_init', target: 'Blocking engine', status: 'ok', detail: 'Loaded default ad and tracker filter rules.', hash: '9e2c14f8a0…' },
      { id: 'a2', action: 'proxy_start', target: 'Localhost guard', status: 'ok', detail: 'Privacy guard ready for temporary agent sessions.', hash: '4b81dc3372…' }
    ],
    extensions: [
      { name: 'Bitwarden', mv: 3, status: 'Verified', detail: 'Storage and popup autofill work cleanly.' },
      { name: '1Password', mv: 3, status: 'Verified', detail: 'Compatible on Developer ID builds.' },
      { name: 'Dark Reader', mv: 3, status: 'Verified', detail: 'Works without chrome.debugger.' },
      { name: 'Refined GitHub', mv: 3, status: 'Verified', detail: 'Content scripts run inside isolated worlds.' },
      { name: 'DevTools Inspector', mv: 3, status: 'Unsupported', detail: 'Requires chrome.debugger, which WebKit does not support.' }
    ],
    browsers: [
      { id: 'arc', name: 'Arc', path: '~/Library/Application Support/Arc/StorableSidebar.json', detected: true, items: 0, spaces: true },
      { id: 'chrome', name: 'Google Chrome', path: '~/Library/Application Support/Google/Chrome/Default/Bookmarks', detected: true, items: 0, spaces: false },
      { id: 'safari', name: 'Safari', path: '~/Library/Safari/Bookmarks.plist', detected: true, items: 0, spaces: false },
      { id: 'brave', name: 'Brave', path: '~/Library/Application Support/BraveSoftware/Brave-Browser/Default/Bookmarks', detected: false, items: 0, spaces: false },
      { id: 'zen', name: 'Zen Browser', path: '~/Library/Application Support/zen/Profiles', detected: false, items: 0, spaces: true }
    ],
    filterLists: [
      { id: 'easylist', name: 'EasyList (Ads)', cached_rules: 0, cached_bytes: 0 },
      { id: 'easyprivacy', name: 'EasyPrivacy (Trackers)', cached_rules: 0, cached_bytes: 0 },
      { id: 'peterlowe', name: "Peter Lowe's Ad & Tracking List", cached_rules: 0, cached_bytes: 0 },
      { id: 'ubo_annoyances', name: 'Cookie & Annoyance Banners', cached_rules: 0, cached_bytes: 0 }
    ],
    aiProviders: [
      { id: 'apple_on_device', label: 'Apple On-Device Model', configured: false, keychainStored: false },
      { id: 'ollama_local', label: 'Local Ollama (127.0.0.1)', configured: true, keychainStored: false },
      { id: 'anthropic_byo', label: 'Claude (Keychain)', configured: false, keychainStored: false }
    ],
    disabledShieldHosts: [],
    shieldBlockLog: [],
    workerRuns: [],
    bookmarks: [],
    history: [],
    downloads: {
      items: [],
      activeCount: 0,
      hasFinished: false,
      downloadDirectory: '~/Downloads',
      askBeforeDownload: false,
      isPrivate: false
    },
    storage: {
      webCacheBytes: 0,
      downloadsMetaBytes: 0,
      downloadsCount: 0,
      historyCount: 0,
      auditBytes: 0,
      filterCacheBytes: 0,
      customRulesBytes: 0,
      totalReclaimableBytes: 0,
      staleRuleListCount: 0,
      recentlyClosedCount: 0,
      runtimeLogCount: 0,
      originIndexCount: 0,
      lastCacheSweepAt: null,
      lastAutoCleanAt: null,
      disableAuditClear: false,
      isPrivate: false,
      policy: {
        autoCleanEnabled: true,
        cacheRetentionDays: 7,
        downloadHistoryDays: 14,
        auditRetentionDays: 14,
        auditMaxBytes: 10485760,
        idleSiteDataDays: 0,
        clearLogsOnQuit: false,
        historyRetentionDays: 90
      }
    },
    theme: {
      accentHex: '#1F4B43',
      lightHex: '#1F4B43',
      darkHex: '#68B0A1',
      softLightHex: '#E6EFEC',
      softDarkHex: '#1B2D29',
      appearance: 'system',
      presets: [
        { id: 'forest', name: 'Forest', lightHex: '#1F4B43', darkHex: '#68B0A1' },
        { id: 'slate', name: 'Slate', lightHex: '#2F4B6E', darkHex: '#7FA6D4' },
        { id: 'cobalt', name: 'Cobalt', lightHex: '#2352A0', darkHex: '#6B9DF2' },
        { id: 'teal', name: 'Teal', lightHex: '#15626B', darkHex: '#5BB8C2' },
        { id: 'indigo', name: 'Indigo', lightHex: '#433899', darkHex: '#968EE8' },
        { id: 'plum', name: 'Plum', lightHex: '#7A2E5C', darkHex: '#D482B3' },
        { id: 'terracotta', name: 'Terracotta', lightHex: '#A13D2D', darkHex: '#E07D6D' },
        { id: 'amber', name: 'Amber', lightHex: '#8F5B12', darkHex: '#E0AD5E' },
        { id: 'graphite', name: 'Graphite', lightHex: '#363A40', darkHex: '#A3A8B2' }
      ]
    }
  };

  function postNative(type, payload) {
    if (hasNativeBridge) {
      window.webkit.messageHandlers.kestrel.postMessage({ type, ...(payload || {}) });
    }
  }

  function loadShortcuts() {
    try {
      const raw = localStorage.getItem(SHORTCUTS_KEY);
      if (raw) {
        const parsed = JSON.parse(raw);
        if (Array.isArray(parsed) && parsed.length) return parsed;
      }
    } catch (_) {}
    return DEFAULT_SHORTCUTS.slice();
  }

  function saveShortcuts(list) {
    try {
      localStorage.setItem(SHORTCUTS_KEY, JSON.stringify(list));
    } catch (_) {}
  }

  function normalizeView(raw) {
    const v = String(raw || '').toLowerCase().trim();
    if (v === 'spaces') return 'profiles';
    if (v === 'agents') return 'automation';
    if (v === 'settings') return 'profiles';
    if (v === 'privacy' || v === 'storage') return 'data';
    if (['home', 'shields', 'bookmarks', 'history', 'downloads', 'profiles', 'data', 'extensions', 'import', 'automation'].includes(v)) return v;
    return 'home';
  }

  const VIEW_TITLES = {
    home: 'New Tab',
    shields: 'Shields',
    bookmarks: 'Bookmarks',
    history: 'History',
    downloads: 'Downloads',
    profiles: 'Profiles',
    data: 'Data & Privacy',
    extensions: 'Extensions',
    import: 'Import',
    automation: 'Automation'
  };

  const VIEW_SCOPES = {
    shields: 'Blocks ads and trackers privately on this Mac.',
    bookmarks: 'Saved locally on this Mac with zero sync telemetry. Export anytime as Netscape HTML.',
    history: 'Stored locally on this Mac (capped at 2,500 URLs). Private windows never record history.',
    downloads: 'Track active downloads, open saved files, or choose your save folder.',
    profiles: 'Customize appearance and keep logins, cookies, and history separate.',
    data: 'Delete caches, logs, and browsing data, or set automatic retention to stay light.',
    extensions: 'Manage browser extensions compatible with macOS WebKit.',
    import: 'Read bookmarks directly from other browsers on this Mac.',
    automation: 'Optional AI tools and safety permissions. Nothing runs without you.'
  };

  window.__kestrelHydrate = (incoming) => {
    if (!incoming || typeof incoming !== 'object') return;
    if (incoming.activeSpace) state.activeSpace = incoming.activeSpace;
    if (typeof incoming.isPrivate === 'boolean') state.isPrivate = incoming.isPrivate;
    if (typeof incoming.isDefaultBrowser === 'boolean') state.isDefaultBrowser = incoming.isDefaultBrowser;
    if (incoming.searchEngine && typeof incoming.searchEngine === 'object') {
      state.searchEngine = { ...state.searchEngine, ...incoming.searchEngine };
    }
    if (incoming.policy) {
      state.policy = incoming.policy;
      const sel = document.getElementById('policy-select');
      if (sel) sel.value = incoming.policy;
    }
    if (typeof incoming.activeAgents === 'number') state.activeAgents = incoming.activeAgents;
    if (incoming.shieldStats) state.shieldStats = incoming.shieldStats;
    if (Array.isArray(incoming.spaces)) state.spaces = incoming.spaces;
    if (Array.isArray(incoming.audit)) state.audit = incoming.audit;
    if (Array.isArray(incoming.browsers)) state.browsers = incoming.browsers;
    if (Array.isArray(incoming.filterLists)) state.filterLists = incoming.filterLists;
    if (Array.isArray(incoming.aiProviders)) state.aiProviders = incoming.aiProviders;
    if (Array.isArray(incoming.extensions) && incoming.extensions.length > 0) state.extensions = incoming.extensions;
    if (Array.isArray(incoming.disabledShieldHosts)) state.disabledShieldHosts = incoming.disabledShieldHosts;
    if (Array.isArray(incoming.shieldBlockLog)) state.shieldBlockLog = incoming.shieldBlockLog;
    if (Array.isArray(incoming.workerRuns)) state.workerRuns = incoming.workerRuns;
    if (Array.isArray(incoming.bookmarks)) state.bookmarks = incoming.bookmarks;
    if (Array.isArray(incoming.history)) state.history = incoming.history;
    if (incoming.theme && typeof incoming.theme === 'object') {
      state.theme = { ...state.theme, ...incoming.theme };
      applyThemeCSS(state.theme);
    }
    if (incoming.downloads && typeof incoming.downloads === 'object') {
      state.downloads = { ...state.downloads, ...incoming.downloads };
    }
    if (incoming.storage && typeof incoming.storage === 'object') {
      state.storage = {
        ...state.storage,
        ...incoming.storage,
        policy: { ...state.storage.policy, ...(incoming.storage.policy || {}) }
      };
    }
    if (typeof incoming.hibernationMinutes === 'number') {
      const hm = document.getElementById('hib-minutes');
      if (hm) hm.value = String(incoming.hibernationMinutes);
    }
    renderAll();
  };

  window.__kestrelApplyTheme = (incomingTheme) => {
    if (!incomingTheme || typeof incomingTheme !== 'object') return;
    state.theme = { ...state.theme, ...incomingTheme };
    applyThemeCSS(state.theme);
    renderTheme();
  };

  window.__kestrelUpdateFavicons = (incoming) => {
    if (!incoming || typeof incoming !== 'object') return;
    let changed = false;
    for (const [host, dataUrl] of Object.entries(incoming)) {
      if (typeof host !== 'string' || typeof dataUrl !== 'string') continue;
      if (!dataUrl.startsWith('data:image/png;base64,')) continue;
      const key = host.toLowerCase().trim();
      if (!key || key.length > 253) continue;
      if (state.favicons[key] !== dataUrl) {
        state.favicons[key] = dataUrl;
        changed = true;
      }
    }
    if (changed && state.view === 'home') renderNTP();
  };

  window.__kestrelUpdateDefaultBrowser = (isDefault) => {
    if (typeof isDefault !== 'boolean') return;
    state.isDefaultBrowser = isDefault;
    renderDefaultBrowser();
  };

  window.__kestrelUpdateSearchEngine = (incoming) => {
    if (!incoming || typeof incoming !== 'object') return;
    state.searchEngine = { ...state.searchEngine, ...incoming };
    renderSearchEngine();
  };

  window.__kestrelUpdatePasswords = (incoming) => {
    if (!Array.isArray(incoming)) return;
    state.passwords = incoming;
    renderPasswords();
  };

  window.__kestrelUpdateExtensions = (incoming) => {
    if (!Array.isArray(incoming)) return;
    state.extensions = incoming;
    renderExtensions();
  };

  window.__kestrelUpdateDownloads = (incomingDownloads) => {
    if (!incomingDownloads || typeof incomingDownloads !== 'object') return;
    state.downloads = { ...state.downloads, ...incomingDownloads };
    renderDownloads();
  };

  window.__kestrelUpdateBookmarks = (incomingBookmarks) => {
    if (!Array.isArray(incomingBookmarks)) return;
    state.bookmarks = incomingBookmarks;
    renderBookmarks();
  };

  window.__kestrelUpdateHistory = (incomingHistory) => {
    if (!Array.isArray(incomingHistory)) return;
    state.history = incomingHistory;
    renderHistory();
  };

  window.__kestrelUpdateStorage = (incomingStorage) => {
    if (!incomingStorage || typeof incomingStorage !== 'object') return;
    state.storage = {
      ...state.storage,
      ...incomingStorage,
      policy: { ...state.storage.policy, ...(incomingStorage.policy || {}) }
    };
    renderStorage();
  };

  function isEffectiveDarkMode(appearance) {
    if (appearance === 'dark') return true;
    if (appearance === 'light') return false;
    return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
  }

  function applyThemeCSS(theme) {
    const root = document.documentElement;
    const appearance = theme.appearance || 'system';
    root.setAttribute('data-appearance', appearance);
    const dark = isEffectiveDarkMode(appearance);
    const accent = dark ? (theme.darkHex || theme.accentHex) : (theme.lightHex || theme.accentHex);
    const soft = dark ? (theme.softDarkHex || '#1b2d29') : (theme.softLightHex || '#e6efec');
    if (accent && /^#[0-9a-fA-F]{6}$/.test(accent)) {
      root.style.setProperty('--accent', accent);
    }
    if (soft && /^#[0-9a-fA-F]{6}$/.test(soft)) {
      root.style.setProperty('--accent-soft', soft);
    }
  }

  window.__kestrelFeedback = (targetId, message, kind) => {
    const el = document.getElementById(targetId);
    if (!el) return;
    el.hidden = false;
    el.textContent = message;
    el.className = 'k-feedback ' + (kind === 'err' ? 'k-feedback-err' : kind === 'warn' ? 'k-feedback-warn' : 'k-feedback-ok');
  };

  function el(tag, attrs, children) {
    const node = document.createElement(tag);
    if (attrs) {
      for (const [k, v] of Object.entries(attrs)) {
        if (k === 'className') node.className = v;
        else if (k === 'textContent') node.textContent = v;
        else node.setAttribute(k, String(v));
      }
    }
    if (Array.isArray(children)) {
      for (const child of children) {
        if (typeof child === 'string') node.appendChild(document.createTextNode(child));
        else if (child) node.appendChild(child);
      }
    }
    return node;
  }

  function switchView(rawNext, focusTab, notifyNative = true) {
    const nextView = normalizeView(rawNext);
    state.view = nextView;

    const ntpEl = document.getElementById('view-ntp');
    const settingsEl = document.getElementById('view-settings');
    const isHome = nextView === 'home';
    if (isHome) lastFaviconRequestSig = '';

    if (ntpEl) ntpEl.hidden = !isHome;
    if (settingsEl) settingsEl.hidden = isHome;

    const title = (isHome && state.isPrivate) ? 'Private Tab' : (VIEW_TITLES[nextView] || 'New Tab');
    document.title = title;

    if (!isHome) {
      const vt = document.getElementById('view-title');
      if (vt) vt.textContent = title;
      const scope = document.getElementById('scope-summary');
      if (scope && VIEW_SCOPES[nextView]) scope.textContent = VIEW_SCOPES[nextView];

      document.querySelectorAll('.k-tab').forEach((tab) => {
        const active = tab.dataset.view === nextView;
        tab.setAttribute('aria-selected', String(active));
        const panel = document.getElementById(tab.getAttribute('aria-controls'));
        if (panel) panel.hidden = !active;
        if (active && focusTab) tab.focus();
      });
    }

    const nextHash = isHome ? '' : '#' + nextView;
    const nextURL = 'kestrel://start' + nextHash;
    if (history && history.replaceState) {
      history.replaceState(null, '', nextHash || location.pathname);
    }
    if (notifyNative) {
      postNative('viewChanged', { url: nextURL, title });
    }
    updateStopButtons();
  }

  function updateStopButtons() {
    const hasActive = state.activeAgents > 0;
    const ntpStop = document.getElementById('btn-kill-ntp');
    const settingsStop = document.getElementById('btn-kill-all');
    if (ntpStop) {
      ntpStop.hidden = !hasActive;
      if (hasActive) ntpStop.textContent = 'Stop agents (' + state.activeAgents + ')';
    }
    if (settingsStop) {
      settingsStop.hidden = !hasActive && state.view !== 'automation';
      settingsStop.textContent = hasActive ? 'Stop agents (' + state.activeAgents + ')' : 'Stop agents';
    }
  }

  const expandedSpaceIDs = new Set();

  function wireRowToggle(btn, detailEl, persistKey) {
    btn.addEventListener('click', () => {
      const expanded = btn.getAttribute('aria-expanded') === 'true';
      btn.setAttribute('aria-expanded', String(!expanded));
      detailEl.hidden = expanded;
      if (persistKey) {
        if (expanded) expandedSpaceIDs.delete(persistKey);
        else expandedSpaceIDs.add(persistKey);
      }
      if (expanded) btn.focus();
    });
  }

  function shortcutHost(rawUrl) {
    try {
      const u = new URL(String(rawUrl || ''));
      if (u.protocol !== 'http:' && u.protocol !== 'https:') return '';
      return String(u.hostname || '').toLowerCase();
    } catch (_) {
      return '';
    }
  }

  function lookupFavicon(host) {
    if (!host) return '';
    if (state.favicons[host]) return state.favicons[host];
    const alt = host.startsWith('www.') ? host.slice(4) : 'www.' + host;
    return state.favicons[alt] || '';
  }

  let lastFaviconRequestSig = '';
  function requestShortcutFavicons(list) {
    if (!hasNativeBridge || state.isPrivate) return;
    const hosts = [];
    const seen = new Set();
    for (const item of list) {
      const h = shortcutHost(item && item.url);
      if (!h || seen.has(h) || lookupFavicon(h)) continue;
      seen.add(h);
      hosts.push(h);
    }
    if (!hosts.length) return;
    const sig = hosts.slice().sort().join(',');
    if (sig === lastFaviconRequestSig) return;
    lastFaviconRequestSig = sig;
    postNative('requestFavicons', { hosts: hosts.slice(0, 24) });
  }

  function renderNTP() {
    const isPriv = state.isPrivate;
    const profileNameEl = document.getElementById('ntp-profile-name');
    const profileDot = document.getElementById('ntp-profile-dot');
    const settingsBtn = document.getElementById('btn-open-settings');
    const headingEl = document.getElementById('ntp-heading');
    const hintEl = document.getElementById('ntp-hint');
    const privIcon = document.getElementById('ntp-private-icon');
    const privNote = document.getElementById('ntp-private-note');
    const shortcutsSection = document.getElementById('ntp-shortcuts-section');
    const linksNav = document.querySelector('.ntp-links');

    if (profileNameEl) profileNameEl.textContent = isPriv ? 'Private Browsing' : state.activeSpace;
    if (profileDot) {
      if (isPriv) {
        profileDot.className = 'ntp-dot';
      } else {
        const activeObj = state.spaces.find((s) => s.name === state.activeSpace);
        const pol = (activeObj && activeObj.policy || state.policy || '').toLowerCase();
        profileDot.className = 'ntp-dot' + (pol.includes('lock') || pol.includes('strict') ? ' ntp-dot-danger' : pol.includes('read') ? ' ntp-dot-muted' : '');
      }
    }
    if (settingsBtn) settingsBtn.hidden = isPriv;
    if (privIcon) privIcon.hidden = !isPriv;
    if (privNote) privNote.hidden = !isPriv;
    if (shortcutsSection) shortcutsSection.hidden = isPriv;
    if (headingEl) headingEl.textContent = isPriv ? 'Private Browsing' : 'Kestrel';
    if (hintEl) {
      hintEl.textContent = isPriv
        ? 'Kestrel doesn’t save your tabs, cookies, or site data in this window.'
        : 'Search or enter a website in the bar above.';
    }
    if (linksNav) {
      linksNav.querySelectorAll('[data-goto]').forEach((btn) => {
        const target = btn.dataset.goto;
        btn.hidden = isPriv && target !== 'shields' && target !== 'downloads';
      });
    }

    const blocked = Number(state.shieldStats.blocked_requests || 0);
    const privEl = document.getElementById('ntp-privacy-summary');
    if (privEl) {
      privEl.innerHTML = '';
      if (isPriv) {
        privEl.textContent = blocked > 0
          ? 'Closes clean · Trackers blocked: ' + blocked.toLocaleString()
          : 'Closes clean · Nothing saved to disk · Shields on';
      } else if (blocked > 0) {
        privEl.appendChild(document.createTextNode('Trackers blocked: '));
        privEl.appendChild(el('strong', { textContent: blocked.toLocaleString() }));
        privEl.appendChild(document.createTextNode(' · Private on this Mac'));
      } else {
        privEl.textContent = 'Ad & tracker blocking is on · Private on this Mac';
      }
    }

    if (isPriv) return;

    const grid = document.getElementById('ntp-shortcuts-grid');
    if (!grid) return;
    grid.innerHTML = '';
    const list = loadShortcuts();

    for (let i = 0; i < list.length; i++) {
      const item = list[i];
      const letter = String(item.name || item.url || '?').trim().charAt(0).toUpperCase() || 'W';
      const host = shortcutHost(item.url);
      const faviconSrc = lookupFavicon(host);
      const iconBox = el('span', { className: 'ntp-monogram', 'aria-hidden': 'true' });
      if (faviconSrc) {
        iconBox.classList.add('ntp-monogram-icon');
        const img = el('img', {
          className: 'ntp-favicon',
          src: faviconSrc,
          alt: '',
          width: 20,
          height: 20,
          decoding: 'async'
        });
        img.addEventListener('error', () => {
          iconBox.classList.remove('ntp-monogram-icon');
          iconBox.textContent = letter;
        }, { once: true });
        iconBox.appendChild(img);
      } else {
        iconBox.textContent = letter;
      }
      const tile = el('button', { type: 'button', className: 'ntp-tile', title: item.url }, [
        iconBox,
        el('span', { className: 'ntp-tile-label', textContent: item.name })
      ]);
      tile.addEventListener('click', () => {
        if (hasNativeBridge) postNative('navigateCurrent', { url: item.url });
        else if (/^https?:\/\//i.test(item.url)) window.open(item.url, '_blank', 'noopener');
      });

      const wrap = el('div', { className: 'ntp-tile-wrap' }, [tile]);
      if (!item.builtin) {
        const rm = el('button', {
          type: 'button',
          className: 'ntp-tile-remove',
          'aria-label': 'Remove ' + item.name,
          title: 'Remove shortcut',
          textContent: '×'
        });
        rm.addEventListener('click', (ev) => {
          ev.stopPropagation();
          const next = loadShortcuts().filter((_, idx) => idx !== i);
          saveShortcuts(next);
          renderNTP();
        });
        wrap.appendChild(rm);
      }
      grid.appendChild(wrap);
    }

    const addBtn = el('button', { type: 'button', className: 'ntp-tile ntp-tile-add', 'aria-label': 'Add favorite shortcut' }, [
      el('span', { className: 'ntp-monogram', 'aria-hidden': 'true', textContent: '+' }),
      el('span', { className: 'ntp-tile-label', textContent: 'Add' })
    ]);
    addBtn.addEventListener('click', () => {
      const form = document.getElementById('ntp-add-form');
      if (form) {
        form.hidden = false;
        const nameInput = document.getElementById('ntp-shortcut-name');
        if (nameInput) nameInput.focus();
      }
    });
    grid.appendChild(addBtn);
    requestShortcutFavicons(list);
  }

  function renderFacts() {
    const spaceEl = document.getElementById('fact-space');
    if (spaceEl) spaceEl.textContent = state.activeSpace;
    const rulesEl = document.getElementById('fact-rules');
    if (rulesEl) rulesEl.textContent = Number(state.shieldStats.compiled_rule_count || 0).toLocaleString();
    const blkEl = document.getElementById('fact-blocked');
    if (blkEl) blkEl.textContent = Number(state.shieldStats.blocked_requests || 0).toLocaleString();
    const labelMap = { readonly: 'Read-only', trusted: 'Trusted', lockdown: 'Strict' };
    const polEl = document.getElementById('fact-policy');
    if (polEl) polEl.textContent = labelMap[state.policy] || state.policy;
  }

  function switchSubView(nextSub) {
    document.querySelectorAll('.k-subtab').forEach((t) => {
      t.setAttribute('aria-selected', String(t.dataset.subview === nextSub));
    });
    document.querySelectorAll('.k-subpanel').forEach((p) => {
      p.hidden = p.dataset.subpanel !== nextSub;
    });
  }

  function renderSpaces() {
    const list = document.getElementById('spaces-list');
    if (!list) return;
    list.innerHTML = '';
    for (const sp of state.spaces) {
      const isExpanded = expandedSpaceIDs.has(sp.id);
      const badgeSuffix = Array.isArray(sp.badges) && sp.badges.length ? ' · ' + sp.badges.join(' · ') : '';
      const detail = el('div', { className: 'k-row-detail' }, [
        el('div', { textContent: sp.detail }),
        el('div', { className: 'k-form-row' }, [
          (() => {
            const b = el('button', { type: 'button', className: 'k-btn k-btn-primary', textContent: 'Switch profile' });
            b.addEventListener('click', () => {
              state.activeSpace = sp.name;
              renderAll();
              postNative('switchSpace', { spaceId: sp.id });
              window.__kestrelFeedback('omni-feedback', 'Switched to ' + sp.name + '.', 'ok');
            });
            return b;
          })(),
          (() => {
            const edit = el('button', { type: 'button', className: 'k-btn', textContent: 'Customize…' });
            edit.addEventListener('click', () => {
              if (hasNativeBridge) postNative('editSpaceIdentity', { spaceId: sp.id });
              else window.__kestrelFeedback('omni-feedback', 'Preview mode: inside Kestrel.app opens proxy, User-Agent, and local-network options.', 'warn');
            });
            return edit;
          })(),
          el('span', { className: 'k-note', textContent: sp.hibernated > 0 ? sp.hibernated + ' paused' : '' })
        ])
      ]);
      detail.hidden = !isExpanded;
      const toggle = el('button', { type: 'button', className: 'k-row-btn', 'aria-expanded': String(isExpanded), 'aria-label': 'Manage ' + sp.name, textContent: 'Manage' });
      wireRowToggle(toggle, detail, sp.id);
      const isActive = sp.name === state.activeSpace;
      const tabLabel = sp.tabs === 1 ? '1 tab' : sp.tabs + ' tabs';
      const head = el('div', { className: 'k-row-head' }, [
        el('div', { className: 'k-row-title', textContent: sp.name }),
        el('div', { className: 'k-row-sub', textContent: tabLabel + ' · ' + sp.policy + badgeSuffix }),
        el('div', { className: 'k-state ' + (isActive ? 'k-state-ok' : 'k-state-muted'), textContent: isActive ? 'Active' : 'Separate' }),
        toggle
      ]);
      list.appendChild(el('div', { className: 'k-row' }, [head, detail]));
    }
  }

  function renderShieldExceptions() {
    const list = document.getElementById('shield-exceptions-list');
    if (!list) return;
    list.innerHTML = '';
    if (!state.disabledShieldHosts.length) {
      list.appendChild(el('div', { className: 'k-empty', textContent: 'Protection is on for every website.' }));
      return;
    }
    for (const host of state.disabledShieldHosts) {
      const btn = el('button', { type: 'button', className: 'k-row-btn', textContent: 'Turn on' });
      btn.addEventListener('click', () => {
        if (hasNativeBridge) postNative('enableShieldHost', { host });
        else {
          state.disabledShieldHosts = state.disabledShieldHosts.filter((h) => h !== host);
          renderShieldExceptions();
        }
      });
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title k-mono', textContent: host }),
          el('div', { className: 'k-row-sub', textContent: 'Blocking paused' }),
          el('div', { className: 'k-state k-state-warn', textContent: 'Paused' }),
          btn
        ])
      ]));
    }
  }

  function renderShieldBlocks() {
    const list = document.getElementById('shield-blocks-list');
    if (!list) return;
    list.innerHTML = '';
    if (!state.shieldBlockLog.length) {
      list.appendChild(el('div', { className: 'k-empty', textContent: 'No blocked requests logged in this session yet.' }));
      return;
    }
    for (const b of state.shieldBlockLog.slice(0, 20)) {
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title k-mono', textContent: b.url }),
          el('div', { className: 'k-row-sub k-mono', textContent: b.rule }),
          el('div', { className: 'k-state k-state-block', textContent: b.layer }),
          el('span', { className: 'k-note k-mono', textContent: Number(b.latency_us || 0).toFixed(1) + ' µs' })
        ])
      ]));
    }
  }

  function renderWorkerRuns() {
    const list = document.getElementById('worker-runs-list');
    if (!list) return;
    list.innerHTML = '';
    if (!state.workerRuns.length) {
      list.appendChild(el('div', { className: 'k-empty', textContent: 'No batch tasks run in this session.' }));
      return;
    }
    for (const w of state.workerRuns) {
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: w.urls + ' page(s) · ' + w.ok + ' fast' }),
          el('div', { className: 'k-row-sub', textContent: w.promoted + ' rendered · ' + w.blocked + ' blocked · ~' + w.tokens + ' tok' }),
          el('div', { className: 'k-state k-state-ok', textContent: 'Done' }),
          el('span', { className: 'k-note k-mono', textContent: w.ms + ' ms' })
        ])
      ]));
    }
  }

  function renderShieldLayers() {
    const list = document.getElementById('shield-layers-list');
    if (!list) return;
    list.innerHTML = '';
    const s = state.shieldStats;
    const layers = [
      {
        name: 'Network content blocking',
        sub: s.slot_count + ' / 5 slots · ' + Number(s.compiled_rule_count || 0).toLocaleString() + ' rules',
        state: 'On',
        detail: 'Runs inside the system WebKit networking process. Capacity: ' + Number(s.max_capacity || 750000).toLocaleString() + ' rules.'
      },
      {
        name: 'Cosmetic hiding & scriptlets',
        sub: 'Ad elements · Cookie banner cleanup',
        state: 'On',
        detail: 'Runs inside an isolated script world. Mean lookup time: ' + Number(s.avg_lookup_us || 0).toFixed(1) + ' µs.'
      },
      {
        name: 'Private session request guard',
        sub: 'Tracking parameter cleanup · Agent Sandbox',
        state: 'Ready',
        detail: 'Checks domain allowlists and removes tracking query parameters for isolated agent sessions.'
      }
    ];
    for (const l of layers) {
      const detail = el('div', { className: 'k-row-detail', hidden: '' }, [el('div', { textContent: l.detail })]);
      const toggle = el('button', { type: 'button', className: 'k-row-btn', 'aria-expanded': 'false', 'aria-label': 'Details for ' + l.name, textContent: 'Details' });
      wireRowToggle(toggle, detail);
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: l.name }),
          el('div', { className: 'k-row-sub', textContent: l.sub }),
          el('div', { className: 'k-state k-state-ok', textContent: l.state }),
          toggle
        ]),
        detail
      ]));
    }
  }

  function renderAudit() {
    const list = document.getElementById('audit-list');
    if (!list) return;
    list.innerHTML = '';
    for (const e of state.audit) {
      const ok = e.status === 'ok' || e.status === 'allowed';
      const detail = el('div', { className: 'k-row-detail', hidden: '' }, [
        el('div', { textContent: e.detail }),
        el('div', { className: 'k-note k-mono', textContent: 'Chain hash: ' + e.hash })
      ]);
      const toggle = el('button', { type: 'button', className: 'k-row-btn', 'aria-expanded': 'false', 'aria-label': 'Details for ' + e.action, textContent: 'Proof' });
      wireRowToggle(toggle, detail);
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: e.action }),
          el('div', { className: 'k-row-sub', textContent: e.target }),
          el('div', { className: 'k-state ' + (ok ? 'k-state-ok' : 'k-state-block'), textContent: e.status }),
          toggle
        ]),
        detail
      ]));
    }
  }

  function renderExtensions() {
    const list = document.getElementById('extensions-list');
    if (!list) return;
    list.innerHTML = '';
    for (const ext of state.extensions) {
      const detail = el('div', { className: 'k-row-detail', hidden: '' }, [el('div', { textContent: ext.detail })]);
      const toggle = el('button', { type: 'button', className: 'k-row-btn', 'aria-expanded': 'false', 'aria-label': 'Notes for ' + ext.name, textContent: 'Notes' });
      wireRowToggle(toggle, detail);
      const isOk = ext.status === 'Loaded' || ext.status === 'Compatible' || ext.status === 'Verified';
      const headChildren = [
        el('div', { className: 'k-row-title', textContent: ext.name }),
        el('div', { className: 'k-row-sub', textContent: 'Manifest V' + ext.mv }),
        el('div', { className: 'k-state ' + (isOk ? 'k-state-ok' : (ext.status === 'Disabled' ? 'k-state-muted' : 'k-state-block')), textContent: ext.status })
      ];
      if (ext.path) {
        const enableBtn = el('button', {
          type: 'button',
          className: 'k-row-btn',
          textContent: ext.isEnabled ? 'Disable' : 'Enable'
        });
        enableBtn.addEventListener('click', () => {
          if (hasNativeBridge) {
            postNative('extensionAction', { action: 'toggle', path: ext.path, enabled: !ext.isEnabled });
          }
        });
        const removeBtn = el('button', {
          type: 'button',
          className: 'k-row-btn',
          textContent: 'Remove'
        });
        removeBtn.addEventListener('click', () => {
          if (hasNativeBridge) {
            postNative('extensionAction', { action: 'remove', path: ext.path });
          }
        });
        headChildren.push(enableBtn, removeBtn);
      }
      headChildren.push(toggle);
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, headChildren),
        detail
      ]));
    }
  }

  function renderBrowsers() {
    const list = document.getElementById('browsers-list');
    if (!list) return;
    list.innerHTML = '';
    for (const b of state.browsers) {
      const actionBtn = el('button', {
        type: 'button',
        className: 'k-row-btn',
        'aria-label': b.detected ? 'Import from ' + b.name : b.name + ' not found',
        textContent: b.detected ? 'Import' : 'Not found'
      });
      if (!b.detected) actionBtn.disabled = true;
      actionBtn.addEventListener('click', () => {
        if (hasNativeBridge) postNative('importBrowser', { browserId: b.id });
        else window.__kestrelFeedback('import-feedback', 'Preview mode: inside Kestrel.app reads ' + b.path + ' locally with 0 bytes uploaded.', 'warn');
      });
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: b.name }),
          el('div', { className: 'k-row-sub', textContent: b.spaces ? 'Bookmarks & folders' : 'Bookmarks' }),
          el('div', { className: 'k-state ' + (b.detected ? 'k-state-ok' : 'k-state-muted'), textContent: b.detected ? 'Found' : 'Not installed' }),
          actionBtn
        ])
      ]));
    }
  }

  function renderFilterLists() {
    const list = document.getElementById('filter-lists');
    if (!list) return;
    list.innerHTML = '';
    for (const fl of state.filterLists) {
      const cached = (fl.cached_rules || 0) > 0;
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: fl.name }),
          el('div', { className: 'k-row-sub', textContent: cached ? (fl.cached_rules.toLocaleString() + ' rules downloaded') : 'Built-in list active' }),
          el('div', { className: 'k-state ' + (cached ? 'k-state-ok' : 'k-state-muted'), textContent: cached ? 'Updated' : 'Built-in' }),
          el('span', { className: 'k-note', textContent: '' })
        ])
      ]));
    }
  }

  function renderAIProviders() {
    const list = document.getElementById('ai-providers-list');
    if (!list) return;
    list.innerHTML = '';
    for (const p of state.aiProviders) {
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: p.label }),
          el('div', { className: 'k-row-sub', textContent: p.keychainStored ? 'Saved in macOS Keychain' : 'No API key required' }),
          el('div', { className: 'k-state ' + (p.configured ? 'k-state-ok' : 'k-state-muted'), textContent: p.configured ? 'Ready' : 'Off' }),
          el('span', { className: 'k-note', textContent: '' })
        ])
      ]));
    }
  }

  function renderSearchEngine() {
    const sel = document.getElementById('search-engine-select');
    const customForm = document.getElementById('search-engine-custom-form');
    const customInput = document.getElementById('search-engine-custom-template');
    const saveBtn = document.getElementById('btn-save-search-engine');
    if (!sel || !customForm || !customInput) return;

    const se = state.searchEngine || {};
    const preset = String(se.preset || 'duckduckgo');
    const presets = Array.isArray(se.presets) ? se.presets : [];
    if (presets.length && sel.options.length !== presets.length) {
      sel.innerHTML = '';
      for (const p of presets) {
        sel.appendChild(el('option', { value: p.id, textContent: p.name }));
      }
    }
    sel.value = preset;
    sel.disabled = Boolean(state.isPrivate);
    customInput.value = String(se.customTemplate || '');
    customInput.disabled = Boolean(state.isPrivate);
    if (saveBtn) saveBtn.disabled = Boolean(state.isPrivate);
    customForm.hidden = preset !== 'custom';
  }

  function renderPasswords() {
    const list = document.getElementById('passwords-list');
    const form = document.getElementById('password-save-form');
    if (!list) return;
    list.textContent = '';
    if (form) form.hidden = Boolean(state.isPrivate);
    if (state.isPrivate) {
      const row = document.createElement('div');
      row.className = 'k-row';
      const msg = document.createElement('span');
      msg.className = 'k-note';
      msg.textContent = 'Unavailable in Private windows.';
      row.appendChild(msg);
      list.appendChild(row);
      return;
    }
    const items = Array.isArray(state.passwords) ? state.passwords : [];
    if (items.length === 0) {
      const row = document.createElement('div');
      row.className = 'k-row';
      const msg = document.createElement('span');
      msg.className = 'k-note';
      msg.textContent = 'No logins saved yet. Add an HTTPS origin below to enable Touch ID autofill.';
      row.appendChild(msg);
      list.appendChild(row);
      return;
    }
    for (const entry of items) {
      const origin = String(entry.origin || '');
      const username = String(entry.username || '(saved login)');
      const row = document.createElement('div');
      row.className = 'k-row';
      const info = document.createElement('div');
      info.className = 'k-row-main';
      const title = document.createElement('div');
      title.className = 'k-row-title k-mono';
      title.textContent = origin;
      const sub = document.createElement('div');
      sub.className = 'k-row-sub';
      sub.textContent = username + ' · ••••••••';
      info.appendChild(title);
      info.appendChild(sub);
      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'k-btn';
      delBtn.textContent = 'Remove';
      delBtn.addEventListener('click', () => {
        if (hasNativeBridge) {
          postNative('passwordAction', { action: 'delete', origin, username });
        } else {
          state.passwords = state.passwords.filter((p) => !(p.origin === origin && p.username === username));
          renderPasswords();
          window.__kestrelFeedback('passwords-feedback', 'Preview: removed ' + origin + '.', 'ok');
        }
      });
      row.appendChild(info);
      row.appendChild(delBtn);
      list.appendChild(row);
    }
  }

  function renderDefaultBrowser() {
    const statusEl = document.getElementById('default-browser-status');
    const btn = document.getElementById('btn-set-default-browser');
    if (!statusEl || !btn) return;
    if (state.isPrivate) {
      statusEl.textContent = 'Unavailable in Private windows';
      btn.disabled = true;
      btn.textContent = 'Set as default browser';
      return;
    }
    if (state.isDefaultBrowser) {
      statusEl.textContent = 'Kestrel is your default browser';
      btn.disabled = true;
      btn.textContent = 'Default browser';
    } else {
      statusEl.textContent = 'Kestrel is not your default browser';
      btn.disabled = false;
      btn.textContent = 'Set as default browser';
    }
  }

  function renderTheme() {
    const t = state.theme || {};
    const selected = String(t.accentHex || '#1F4B43').toUpperCase();
    const appearance = t.appearance || 'system';
    const dark = isEffectiveDarkMode(appearance);

    document.querySelectorAll('.k-seg-btn[data-appearance]').forEach((btn) => {
      btn.setAttribute('aria-pressed', String(btn.dataset.appearance === appearance));
    });

    const colorInput = document.getElementById('theme-custom-color');
    const hexLabel = document.getElementById('theme-hex-label');
    if (colorInput && /^#[0-9A-F]{6}$/.test(selected)) colorInput.value = selected.toLowerCase();
    if (hexLabel) hexLabel.textContent = selected;

    const swatches = document.getElementById('theme-swatches');
    if (!swatches) return;
    swatches.innerHTML = '';
    const presets = Array.isArray(t.presets) ? t.presets : [];
    for (const p of presets) {
      const isSelected = String(p.lightHex).toUpperCase() === selected;
      const swatchColor = dark ? p.darkHex : p.lightHex;
      const btn = el('button', {
        type: 'button',
        className: 'k-swatch',
        role: 'radio',
        'aria-checked': String(isSelected),
        'aria-label': p.name,
        title: p.name + ' (' + p.lightHex + ')'
      });
      btn.style.setProperty('--swatch-color', swatchColor);
      btn.addEventListener('click', () => {
        state.theme = {
          ...state.theme,
          accentHex: p.lightHex,
          lightHex: p.lightHex,
          darkHex: p.darkHex
        };
        applyThemeCSS(state.theme);
        renderTheme();
        if (hasNativeBridge) {
          postNative('setTheme', { accentHex: p.lightHex });
        } else {
          window.__kestrelFeedback('theme-feedback', 'Preview: theme color set to ' + p.name + '.', 'ok');
        }
      });
      swatches.appendChild(btn);
    }
  }

  function renderDownloads() {
    const dl = state.downloads || { items: [], activeCount: 0, downloadDirectory: '~/Downloads', askBeforeDownload: false };
    const activeEl = document.getElementById('dl-fact-active');
    const totalEl = document.getElementById('dl-fact-total');
    const dirEl = document.getElementById('dl-fact-dir');
    const askEl = document.getElementById('dl-ask-before');
    const clearBtn = document.getElementById('btn-dl-clear');
    const list = document.getElementById('downloads-list');

    const items = Array.isArray(dl.items) ? dl.items : [];
    if (activeEl) activeEl.textContent = String(dl.activeCount || 0);
    if (totalEl) totalEl.textContent = String(items.length);
    if (dirEl) {
      const rawDir = String(dl.downloadDirectory || '~/Downloads');
      dirEl.textContent = rawDir.replace(/^\/Users\/[^/]+/, '~');
      dirEl.title = rawDir;
    }
    if (askEl) askEl.checked = Boolean(dl.askBeforeDownload);
    if (clearBtn) clearBtn.disabled = !items.some((i) => i.status !== 'in_progress');
    if (!list) return;

    const query = (document.getElementById('dl-search')?.value || '').trim().toLowerCase();
    const filtered = query
      ? items.filter((i) =>
          String(i.filename || '').toLowerCase().includes(query) ||
          String(i.sourceURL || '').toLowerCase().includes(query))
      : items;

    list.innerHTML = '';
    if (!filtered.length) {
      list.appendChild(el('div', {
        className: 'k-empty',
        textContent: query ? 'No downloads match "' + query + '".' : 'No downloads yet. Files you download will appear here.'
      }));
      return;
    }

    for (const item of filtered) {
      const isProgress = item.status === 'in_progress';
      const isDone = item.status === 'completed';
      const isFailed = item.status === 'failed';
      const stateClass = isDone ? (item.fileExists ? 'k-state-ok' : 'k-state-muted')
        : isFailed ? 'k-state-block'
        : isProgress ? 'k-state-warn'
        : 'k-state-muted';

      const subText = isProgress
        ? (item.formattedSize || '0 B') + ' · ' + (item.sourceURL || '')
        : isFailed
          ? (item.errorMessage || 'Download failed')
          : isDone
            ? (item.fileExists ? (item.formattedSize || '') : 'Moved or deleted')
            : 'Cancelled';

      const titleCol = el('div', { className: 'k-row-title', textContent: item.filename || 'download', title: item.destinationPath || '' });
      if (isProgress) {
        const pct = typeof item.progress === 'number' ? Math.max(4, Math.min(100, Math.round(item.progress * 100))) : 35;
        const bar = el('div', { className: 'k-dl-progress' }, [
          el('div', { className: 'k-dl-progress-bar' })
        ]);
        bar.firstChild.style.width = pct + '%';
        titleCol.appendChild(bar);
      }

      const actions = el('div', { className: 'k-dl-actions' });
      const mkBtn = (label, action) => {
        const b = el('button', { type: 'button', className: 'k-row-btn', textContent: label });
        b.addEventListener('click', () => postNative('downloadAction', { action, id: item.id }));
        return b;
      };
      if (isProgress) {
        actions.appendChild(mkBtn('Cancel', 'cancel'));
      } else if (isDone) {
        if (item.fileExists) {
          actions.appendChild(mkBtn('Open', 'open'));
          actions.appendChild(mkBtn('Finder', 'reveal'));
        }
        actions.appendChild(mkBtn('Remove', 'remove'));
      } else {
        actions.appendChild(mkBtn('Retry', 'retry'));
        actions.appendChild(mkBtn('Remove', 'remove'));
      }

      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          titleCol,
          el('div', { className: 'k-row-sub', textContent: subText, title: item.sourceURL || '' }),
          el('div', { className: 'k-state ' + stateClass, textContent: item.statusLabel || item.status }),
          actions
        ])
      ]));
    }
  }

  function formatBytes(bytes) {
    const n = Number(bytes || 0);
    if (!Number.isFinite(n) || n <= 0) return '0 B';
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
    if (n < 1024 * 1024 * 1024) return (n / (1024 * 1024)).toFixed(1) + ' MB';
    return (n / (1024 * 1024 * 1024)).toFixed(2) + ' GB';
  }

  function renderStorage() {
    const s = state.storage || {};
    const p = s.policy || {};
    const setTxt = (id, text) => {
      const node = document.getElementById(id);
      if (node) node.textContent = text;
    };
    setTxt('data-fact-total', formatBytes(s.totalReclaimableBytes));
    setTxt('data-fact-cache', formatBytes(s.webCacheBytes));
    setTxt('data-fact-audit', formatBytes(s.auditBytes));
    setTxt('data-fact-filters', formatBytes(s.filterCacheBytes));

    const staleNote = s.staleRuleListCount > 0 ? ` · ${s.staleRuleListCount} stale rule slot(s)` : '';
    setTxt('clr-logs-meta', `${s.recentlyClosedCount || 0} closed tabs, ${s.runtimeLogCount || 0} runtime log entries${staleNote}`);
    setTxt('clr-history-meta', `${s.historyCount || 0} visited URL(s) stored locally`);
    setTxt('clr-downloads-meta', `${s.downloadsCount || 0} entries (${formatBytes(s.downloadsMetaBytes)}) — never deletes saved files`);

    const auditCb = document.getElementById('clr-audit');
    if (auditCb) {
      auditCb.disabled = Boolean(s.disableAuditClear);
      if (s.disableAuditClear) auditCb.checked = false;
    }
    setTxt(
      'clr-audit-meta',
      s.disableAuditClear
        ? 'Locked by managed MDM policy'
        : `Clears the entire hash-chained session audit log (${formatBytes(s.auditBytes)})`
    );

    const retEnabled = document.getElementById('ret-enabled');
    const retCache = document.getElementById('ret-cache-days');
    const retDl = document.getElementById('ret-download-days');
    const retHist = document.getElementById('ret-history-days');
    const retAudit = document.getElementById('ret-audit-days');
    const retSite = document.getElementById('ret-site-days');
    const retQuit = document.getElementById('ret-clear-quit');

    if (retEnabled) retEnabled.checked = Boolean(p.autoCleanEnabled);
    if (retCache) retCache.value = String(p.cacheRetentionDays ?? 7);
    if (retDl) retDl.value = String(p.downloadHistoryDays ?? 14);
    if (retHist) retHist.value = String(p.historyRetentionDays ?? 90);
    if (retAudit) retAudit.value = String(p.auditRetentionDays ?? 14);
    if (retSite) retSite.value = String(p.idleSiteDataDays ?? 0);
    if (retQuit) retQuit.checked = Boolean(p.clearLogsOnQuit);

    const noteParts = [];
    if (s.lastAutoCleanAt) {
      const dt = new Date(s.lastAutoCleanAt);
      if (!Number.isNaN(dt.getTime())) noteParts.push('Last auto-clean: ' + dt.toLocaleString());
    }
    if (s.lastCacheSweepAt) {
      const dt = new Date(s.lastCacheSweepAt);
      if (!Number.isNaN(dt.getTime())) noteParts.push('Last cache sweep: ' + dt.toLocaleDateString());
    }
    if (p.idleSiteDataDays > 0) {
      noteParts.push(`Tracking ${s.originIndexCount || 0} origin(s) for idle expiry (pinned & active tabs protected)`);
    }
    setTxt('ret-status-note', noteParts.length ? noteParts.join(' · ') : 'No automatic cleanup recorded yet.');
  }

  function renderBookmarks() {
    const items = Array.isArray(state.bookmarks) ? state.bookmarks : [];
    const totalEl = document.getElementById('bm-fact-total');
    const foldersEl = document.getElementById('bm-fact-folders');
    const storageEl = document.getElementById('bm-fact-storage');
    const list = document.getElementById('bookmarks-list');

    const folders = new Set(items.map((i) => i.folder || 'Bookmarks'));
    if (totalEl) totalEl.textContent = String(items.length);
    if (foldersEl) foldersEl.textContent = String(items.length ? folders.size : 0);
    if (storageEl) storageEl.textContent = state.isPrivate ? 'Memory only' : 'Local';
    if (!list) return;

    const query = (document.getElementById('bm-search')?.value || '').trim().toLowerCase();
    const filtered = query
      ? items.filter((i) =>
          String(i.title || '').toLowerCase().includes(query) ||
          String(i.url || '').toLowerCase().includes(query) ||
          String(i.folder || '').toLowerCase().includes(query))
      : items;

    list.innerHTML = '';
    if (!filtered.length) {
      list.appendChild(el('div', {
        className: 'k-empty',
        textContent: query ? 'No bookmarks match "' + query + '".' : 'No bookmarks saved yet. Press ⌘⌥D or click the star in the address bar.'
      }));
      return;
    }

    for (const bm of filtered) {
      const editTitle = el('input', { className: 'k-input', type: 'text', value: bm.title || '', 'aria-label': 'Edit title', maxlength: '160' });
      const editFolder = el('input', { className: 'k-input', type: 'text', value: bm.folder || 'Bookmarks', 'aria-label': 'Edit folder', maxlength: '64', style: 'width:10rem' });
      const saveBtn = el('button', { type: 'button', className: 'k-btn k-btn-primary', textContent: 'Save' });
      const delBtn = el('button', { type: 'button', className: 'k-btn k-btn-danger', textContent: 'Delete' });
      const detail = el('div', { className: 'k-row-detail', hidden: '' }, [
        el('div', { className: 'k-form-row' }, [editTitle, editFolder, saveBtn, delBtn])
      ]);

      saveBtn.addEventListener('click', () => {
        const nextTitle = editTitle.value.trim() || bm.title;
        const nextFolder = editFolder.value.trim() || 'Bookmarks';
        if (hasNativeBridge) {
          postNative('bookmarkAction', { action: 'update', id: bm.id, title: nextTitle, folder: nextFolder });
        } else {
          bm.title = nextTitle;
          bm.folder = nextFolder;
          renderBookmarks();
        }
      });
      delBtn.addEventListener('click', () => {
        if (hasNativeBridge) {
          postNative('bookmarkAction', { action: 'remove', id: bm.id });
        } else {
          state.bookmarks = state.bookmarks.filter((x) => x.id !== bm.id);
          renderBookmarks();
        }
      });

      const editToggle = el('button', { type: 'button', className: 'k-row-btn', 'aria-expanded': 'false', textContent: 'Edit' });
      wireRowToggle(editToggle, detail);

      const openBtn = el('button', { type: 'button', className: 'k-row-btn', textContent: 'Open' });
      openBtn.addEventListener('click', () => {
        if (hasNativeBridge) postNative('bookmarkAction', { action: 'open', url: bm.url });
        else if (/^https?:\/\//i.test(String(bm.url || ''))) window.open(bm.url, '_blank', 'noopener');
      });

      const actions = el('div', { className: 'k-dl-actions' }, [openBtn, editToggle]);
      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: bm.title || bm.url, title: bm.url }),
          el('div', { className: 'k-row-sub k-mono', textContent: bm.url, title: bm.url }),
          el('div', { className: 'k-state k-state-muted', textContent: bm.folder || 'Bookmarks' }),
          actions
        ]),
        detail
      ]));
    }
  }

  function renderHistory() {
    const items = Array.isArray(state.history) ? state.history : [];
    const pagesEl = document.getElementById('hist-fact-pages');
    const visitsEl = document.getElementById('hist-fact-visits');
    const storageEl = document.getElementById('hist-fact-storage');
    const list = document.getElementById('history-list');

    const totalVisits = items.reduce((sum, i) => sum + Number(i.visitCount || 1), 0);
    if (pagesEl) pagesEl.textContent = String(items.length);
    if (visitsEl) visitsEl.textContent = String(totalVisits);
    if (storageEl) storageEl.textContent = state.isPrivate ? 'Off' : 'Local';
    if (!list) return;

    const query = (document.getElementById('hist-search')?.value || '').trim().toLowerCase();
    const filtered = query
      ? items.filter((i) =>
          String(i.title || '').toLowerCase().includes(query) ||
          String(i.url || '').toLowerCase().includes(query))
      : items;

    list.innerHTML = '';
    if (!filtered.length) {
      list.appendChild(el('div', {
        className: 'k-empty',
        textContent: state.isPrivate
          ? 'Private windows never record browsing history.'
          : query
            ? 'No history entries match "' + query + '".'
            : 'No browsing history yet. Sites you visit will appear here.'
      }));
      return;
    }

    for (const h of filtered) {
      const openBtn = el('button', { type: 'button', className: 'k-row-btn', textContent: 'Open' });
      openBtn.addEventListener('click', () => {
        if (hasNativeBridge) postNative('historyAction', { action: 'open', url: h.url });
        else if (/^https?:\/\//i.test(String(h.url || ''))) window.open(h.url, '_blank', 'noopener');
      });

      const removeBtn = el('button', { type: 'button', className: 'k-row-btn', textContent: 'Remove' });
      removeBtn.addEventListener('click', () => {
        if (hasNativeBridge) postNative('historyAction', { action: 'remove', id: h.id });
        else {
          state.history = state.history.filter((x) => x.id !== h.id);
          renderHistory();
        }
      });

      let when = '';
      if (h.lastVisitedAt) {
        const dt = new Date(h.lastVisitedAt);
        if (!Number.isNaN(dt.getTime())) when = dt.toLocaleString();
      }
      const visitLabel = Number(h.visitCount || 1) === 1 ? '1 visit' : Number(h.visitCount) + ' visits';
      const subText = when ? (h.url + ' · ' + when) : h.url;

      list.appendChild(el('div', { className: 'k-row' }, [
        el('div', { className: 'k-row-head' }, [
          el('div', { className: 'k-row-title', textContent: h.title || h.url, title: h.url }),
          el('div', { className: 'k-row-sub k-mono', textContent: subText, title: h.url }),
          el('div', { className: 'k-state k-state-muted', textContent: visitLabel }),
          el('div', { className: 'k-dl-actions' }, [openBtn, removeBtn])
        ])
      ]));
    }
  }

  function renderAll() {
    renderNTP();
    renderFacts();
    renderTheme();
    renderSearchEngine();
    renderPasswords();
    renderDefaultBrowser();
    renderBookmarks();
    renderHistory();
    renderDownloads();
    renderStorage();
    renderSpaces();
    renderShieldLayers();
    renderShieldExceptions();
    renderShieldBlocks();
    renderWorkerRuns();
    renderFilterLists();
    renderAIProviders();
    renderAudit();
    renderExtensions();
    renderBrowsers();
    updateStopButtons();
  }

  // NTP navigation & shortcut events
  document.getElementById('btn-open-settings')?.addEventListener('click', () => switchView('profiles', false));
  document.getElementById('btn-back-ntp')?.addEventListener('click', () => switchView('home', false));
  document.querySelectorAll('.ntp-link[data-goto]').forEach((btn) => {
    btn.addEventListener('click', () => switchView(btn.dataset.goto, false));
  });

  document.getElementById('btn-cancel-shortcut')?.addEventListener('click', () => {
    const form = document.getElementById('ntp-add-form');
    if (form) form.hidden = true;
  });

  document.getElementById('ntp-add-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    const nameInput = document.getElementById('ntp-shortcut-name');
    const urlInput = document.getElementById('ntp-shortcut-url');
    const rawUrl = (urlInput?.value || '').trim();
    if (!rawUrl) return;
    const url = /^https?:\/\//i.test(rawUrl) ? rawUrl : 'https://' + rawUrl;
    let name = (nameInput?.value || '').trim();
    if (!name) {
      try { name = new URL(url).hostname.replace(/^www\./, ''); }
      catch (_) { name = rawUrl; }
    }
    const list = loadShortcuts();
    list.push({ name, url, builtin: false });
    saveShortcuts(list);
    if (nameInput) nameInput.value = '';
    if (urlInput) urlInput.value = '';
    const form = document.getElementById('ntp-add-form');
    if (form) form.hidden = true;
    renderNTP();
  });

  // Sub-tabs inside Automation
  document.querySelectorAll('.k-subtab').forEach((sub) => {
    sub.addEventListener('click', () => switchSubView(sub.dataset.subview));
  });

  document.getElementById('btn-copy-mcp-slim')?.addEventListener('click', () => {
    const txt = JSON.stringify({ mcpServers: { kestrel: { command: 'kestrel', args: ['mcp', '--slim'] } } }, null, 2);
    if (hasNativeBridge) postNative('copyText', { text: txt });
    else if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(txt).then(() => {
        window.__kestrelFeedback('agent-feedback', 'Copied --slim MCP configuration (10 core tools).', 'ok');
      }).catch(() => {
        window.__kestrelFeedback('agent-feedback', 'Clipboard access denied — copy snippet manually.', 'warn');
      });
    }
  });

  // Settings tab bar
  document.querySelectorAll('.k-tab').forEach((tab) => {
    tab.addEventListener('click', () => switchView(tab.dataset.view, false));
    tab.addEventListener('keydown', (ev) => {
      const tabs = Array.from(document.querySelectorAll('.k-tab'));
      const idx = tabs.indexOf(tab);
      if (ev.key === 'ArrowRight' || ev.key === 'ArrowDown') {
        ev.preventDefault();
        switchView(tabs[(idx + 1) % tabs.length].dataset.view, true);
      } else if (ev.key === 'ArrowLeft' || ev.key === 'ArrowUp') {
        ev.preventDefault();
        switchView(tabs[(idx - 1 + tabs.length) % tabs.length].dataset.view, true);
      } else if (ev.key === 'Home') {
        ev.preventDefault();
        switchView(tabs[0].dataset.view, true);
      } else if (ev.key === 'End') {
        ev.preventDefault();
        switchView(tabs[tabs.length - 1].dataset.view, true);
      }
    });
  });

  document.getElementById('btn-hibernate')?.addEventListener('click', () => {
    postNative('hibernateIdle');
    window.__kestrelFeedback('omni-feedback', hasNativeBridge ? 'Paused unused tabs to free memory.' : 'Preview mode: pauses inactive tabs to free memory.', 'ok');
  });

  const handleStopAgents = () => {
    postNative('killAllAgents');
    state.activeAgents = 0;
    updateStopButtons();
    switchView('automation', false);
    window.__kestrelFeedback('agent-feedback', 'All automated tasks stopped.', 'err');
  };
  document.getElementById('btn-kill-all')?.addEventListener('click', handleStopAgents);
  document.getElementById('btn-kill-ntp')?.addEventListener('click', handleStopAgents);

  document.getElementById('shield-test-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    const url = document.getElementById('shield-test-url').value.trim();
    if (hasNativeBridge) {
      postNative('checkShieldUrl', { url });
    } else {
      const blocked = /(doubleclick|googlesyndication|google-analytics|criteo|taboola|outbrain)/i.test(url);
      window.__kestrelFeedback(
        'shield-test-feedback',
        blocked ? 'Blocked by filter rule (' + url + ').' : 'Allowed in preview (' + url + ').',
        blocked ? 'ok' : 'warn'
      );
    }
  });

  document.getElementById('btn-reload-rules')?.addEventListener('click', () => {
    const rules = document.getElementById('custom-rules').value;
    if (hasNativeBridge) postNative('reloadRules', { rules });
    else document.getElementById('rules-feedback').textContent = 'Preview mode: rules apply live inside Kestrel.app.';
  });

  document.getElementById('policy-select')?.addEventListener('change', (ev) => {
    state.policy = ev.target.value;
    renderFacts();
    postNative('setPolicy', { policy: state.policy });
    window.__kestrelFeedback('agent-feedback', 'Permission level updated to ' + ev.target.options[ev.target.selectedIndex].text + '.', 'ok');
  });

  document.getElementById('btn-verify-audit')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('verifyAudit');
    else window.__kestrelFeedback('agent-feedback', 'Activity log chain looks intact (preview).', 'ok');
  });

  document.getElementById('btn-copy-mcp')?.addEventListener('click', () => {
    const txt = document.getElementById('mcp-snippet').textContent;
    if (hasNativeBridge) postNative('copyText', { text: txt });
    else if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(txt).then(() => {
        window.__kestrelFeedback('agent-feedback', 'Copied MCP configuration.', 'ok');
      }).catch(() => {
        window.__kestrelFeedback('agent-feedback', 'Clipboard access denied — copy manually.', 'warn');
      });
    }
  });

  document.getElementById('camel-test-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    const action = document.getElementById('camel-action').value;
    const url = document.getElementById('camel-url').value.trim();
    const sensitivity = document.getElementById('camel-sensitivity').value;
    if (hasNativeBridge) {
      postNative('evalCamel', { action, url, sensitivity });
    } else {
      if (action === 'shell') {
        window.__kestrelFeedback('camel-test-result', 'Blocked: shell commands are disabled in Kestrel.', 'err');
      } else if (sensitivity === 'secret' && (action === 'fetch_external' || action === 'send_email')) {
        window.__kestrelFeedback('camel-test-result', 'Blocked: secret data cannot be sent to ' + url + '.', 'err');
      } else if (action === 'payment' || action === 'send_email') {
        window.__kestrelFeedback('camel-test-result', 'Requires Touch ID approval before continuing.', 'warn');
      } else {
        window.__kestrelFeedback('camel-test-result', 'Allowed under ' + state.policy + ' permissions.', 'ok');
      }
    }
  });

  document.getElementById('btn-audit-manifest')?.addEventListener('click', () => {
    const raw = document.getElementById('manifest-input').value;
    if (hasNativeBridge) {
      postNative('auditManifest', { manifest: raw });
    } else {
      try {
        const parsed = JSON.parse(raw);
        const perms = [].concat(parsed.permissions || []);
        const bad = perms.filter((p) => p === 'debugger' || p === 'pageCapture' || p === 'webRequestBlocking');
        if (parsed.devtools_page) bad.push('devtools_page');
        if (bad.length) window.__kestrelFeedback('manifest-result', 'Unsupported APIs: ' + bad.join(', ') + '.', 'err');
        else window.__kestrelFeedback('manifest-result', 'Compatible: no unsupported APIs found for ' + (parsed.name || 'extension') + '.', 'ok');
      } catch (e) {
        window.__kestrelFeedback('manifest-result', 'Invalid JSON: ' + e.message, 'err');
      }
    }
  });

  document.getElementById('space-create-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    const input = document.getElementById('new-space-name');
    const name = (input.value || '').trim();
    if (!name) return;
    input.value = '';
    if (hasNativeBridge) postNative('createSpace', { name });
    else {
      state.spaces.push({ id: name.toLowerCase(), name, storeId: 'store-' + name.toLowerCase(), tabs: 0, hibernated: 0, policy: 'Read-only', detail: 'Separate logins, cookies, and browsing data.' });
      renderSpaces();
    }
  });

  document.getElementById('hib-minutes')?.addEventListener('change', (ev) => {
    const mins = Math.max(1, Number(ev.target.value || 15));
    postNative('setHibernationMinutes', { minutes: mins });
  });

  document.getElementById('search-engine-select')?.addEventListener('change', (ev) => {
    const preset = String(ev.target.value || 'duckduckgo');
    const customForm = document.getElementById('search-engine-custom-form');
    const customInput = document.getElementById('search-engine-custom-template');
    if (state.isPrivate) {
      renderSearchEngine();
      window.__kestrelFeedback('search-engine-feedback', 'Switch to a normal window to change the search engine.', 'warn');
      return;
    }
    if (preset === 'custom') {
      if (customForm) customForm.hidden = false;
      customInput?.focus();
      return;
    }
    if (customForm) customForm.hidden = true;
    const customTemplate = String(customInput?.value || '');
    if (hasNativeBridge) {
      postNative('setSearchEngine', { preset, customTemplate });
    } else {
      state.searchEngine = { ...state.searchEngine, preset };
      renderSearchEngine();
      window.__kestrelFeedback('search-engine-feedback', 'Preview: search engine set to ' + preset + '.', 'ok');
    }
  });

  document.getElementById('search-engine-custom-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    if (state.isPrivate) {
      window.__kestrelFeedback('search-engine-feedback', 'Switch to a normal window to change the search engine.', 'warn');
      return;
    }
    const customTemplate = String(document.getElementById('search-engine-custom-template')?.value || '').trim();
    if (hasNativeBridge) {
      postNative('setSearchEngine', { preset: 'custom', customTemplate });
    } else {
      const ok = /^https:\/\/[^/@\s]+(?:\/|\?|#).*%s/i.test(customTemplate);
      if (!ok) {
        window.__kestrelFeedback('search-engine-feedback', 'Custom template must use https://, have a valid host, contain no userinfo@, and include %s in the path or query.', 'err');
        return;
      }
      state.searchEngine = { ...state.searchEngine, preset: 'custom', customTemplate, displayName: 'Custom' };
      renderSearchEngine();
      window.__kestrelFeedback('search-engine-feedback', 'Preview: custom search engine saved.', 'ok');
    }
  });

  document.getElementById('password-save-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    if (state.isPrivate) {
      window.__kestrelFeedback('passwords-feedback', 'Switch to a normal window to manage saved logins.', 'warn');
      return;
    }
    const originInput = document.getElementById('pw-origin');
    const userInput = document.getElementById('pw-username');
    const pwInput = document.getElementById('pw-secret');
    const origin = String(originInput?.value || '').trim();
    const username = String(userInput?.value || '').trim();
    const password = String(pwInput?.value || '');
    if (pwInput) pwInput.value = '';
    if (!/^https:\/\/[^/@\s]+/i.test(origin)) {
      window.__kestrelFeedback('passwords-feedback', 'Enter a valid https:// origin (for example https://example.com).', 'err');
      return;
    }
    if (!username || !password) {
      window.__kestrelFeedback('passwords-feedback', 'Enter both a username and password.', 'err');
      return;
    }
    if (hasNativeBridge) {
      postNative('passwordAction', { action: 'save', origin, username, password });
      if (originInput) originInput.value = '';
      if (userInput) userInput.value = '';
    } else {
      state.passwords = [...state.passwords.filter((p) => p.origin !== origin), { origin, username }];
      renderPasswords();
      if (originInput) originInput.value = '';
      if (userInput) userInput.value = '';
      window.__kestrelFeedback('passwords-feedback', 'Preview: saved login for ' + origin + '.', 'ok');
    }
  });

  document.getElementById('btn-set-default-browser')?.addEventListener('click', () => {
    if (state.isPrivate) {
      window.__kestrelFeedback('default-browser-feedback', 'Switch to a normal window to change the default browser.', 'warn');
      return;
    }
    if (hasNativeBridge) {
      postNative('setDefaultBrowser');
    } else {
      state.isDefaultBrowser = true;
      renderDefaultBrowser();
      window.__kestrelFeedback('default-browser-feedback', 'Preview mode: requests macOS default browser prompt inside Kestrel.app.', 'ok');
    }
  });

  // Theme controls
  document.querySelectorAll('.k-seg-btn[data-appearance]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const mode = btn.dataset.appearance;
      state.theme = { ...state.theme, appearance: mode };
      applyThemeCSS(state.theme);
      renderTheme();
      if (hasNativeBridge) postNative('setTheme', { appearance: mode });
      else window.__kestrelFeedback('theme-feedback', 'Preview: appearance set to ' + mode + '.', 'ok');
    });
  });

  let customColorTimer = null;
  document.getElementById('theme-custom-color')?.addEventListener('input', (ev) => {
    const hex = String(ev.target.value || '').toUpperCase();
    if (!/^#[0-9A-F]{6}$/.test(hex)) return;
    state.theme = { ...state.theme, accentHex: hex, lightHex: hex, darkHex: hex };
    applyThemeCSS(state.theme);
    const hexLabel = document.getElementById('theme-hex-label');
    if (hexLabel) hexLabel.textContent = hex;
    clearTimeout(customColorTimer);
    customColorTimer = setTimeout(() => {
      if (hasNativeBridge) postNative('setTheme', { accentHex: hex });
    }, 100);
  });

  document.getElementById('theme-custom-color')?.addEventListener('change', (ev) => {
    const hex = String(ev.target.value || '').toUpperCase();
    if (!/^#[0-9A-F]{6}$/.test(hex)) return;
    clearTimeout(customColorTimer);
    if (hasNativeBridge) postNative('setTheme', { accentHex: hex });
    else window.__kestrelFeedback('theme-feedback', 'Preview: custom color set to ' + hex + '.', 'ok');
  });

  document.getElementById('btn-theme-reset')?.addEventListener('click', () => {
    const def = { accentHex: '#1F4B43', lightHex: '#1F4B43', darkHex: '#68B0A1', softLightHex: '#E6EFEC', softDarkHex: '#1B2D29', appearance: 'system' };
    state.theme = { ...state.theme, ...def };
    applyThemeCSS(state.theme);
    renderTheme();
    if (hasNativeBridge) postNative('setTheme', { accentHex: '#1F4B43', appearance: 'system' });
    else window.__kestrelFeedback('theme-feedback', 'Preview: theme reset to Kestrel Forest.', 'ok');
  });

  if (window.matchMedia) {
    window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
      if ((state.theme.appearance || 'system') === 'system') {
        applyThemeCSS(state.theme);
        renderTheme();
      }
    });
  }

  // Bookmarks controls
  document.getElementById('bm-search')?.addEventListener('input', () => renderBookmarks());
  document.getElementById('btn-bm-toggle-add')?.addEventListener('click', () => {
    const form = document.getElementById('bm-add-form');
    if (!form) return;
    form.hidden = !form.hidden;
    if (!form.hidden) document.getElementById('bm-add-url')?.focus();
  });
  document.getElementById('btn-bm-cancel-add')?.addEventListener('click', () => {
    const form = document.getElementById('bm-add-form');
    if (form) form.hidden = true;
  });
  document.getElementById('bm-add-form')?.addEventListener('submit', (ev) => {
    ev.preventDefault();
    const titleInput = document.getElementById('bm-add-title');
    const urlInput = document.getElementById('bm-add-url');
    const folderInput = document.getElementById('bm-add-folder');
    const rawUrl = (urlInput?.value || '').trim();
    if (!rawUrl) return;
    const url = /^https?:\/\//i.test(rawUrl) ? rawUrl : 'https://' + rawUrl;
    const title = (titleInput?.value || '').trim();
    const folder = (folderInput?.value || '').trim() || 'Bookmarks';
    if (hasNativeBridge) {
      postNative('bookmarkAction', { action: 'add', title, url, folder });
    } else {
      state.bookmarks.unshift({ id: String(Date.now()), title: title || url, url, folder, createdAt: new Date().toISOString() });
      renderBookmarks();
      window.__kestrelFeedback('bookmarks-feedback', 'Preview: bookmark added.', 'ok');
    }
    if (titleInput) titleInput.value = '';
    if (urlInput) urlInput.value = '';
    const form = document.getElementById('bm-add-form');
    if (form) form.hidden = true;
  });
  document.getElementById('btn-bm-import')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('bookmarkAction', { action: 'importHTML' });
    else window.__kestrelFeedback('bookmarks-feedback', 'Preview mode: imports Netscape HTML inside Kestrel.app.', 'warn');
  });
  document.getElementById('btn-bm-export')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('bookmarkAction', { action: 'exportHTML' });
    else window.__kestrelFeedback('bookmarks-feedback', 'Preview mode: exports Netscape HTML inside Kestrel.app.', 'warn');
  });

  // History controls
  document.getElementById('hist-search')?.addEventListener('input', () => renderHistory());
  document.getElementById('btn-hist-clear')?.addEventListener('click', () => {
    const range = document.getElementById('hist-clear-range')?.value || 'allTime';
    if (hasNativeBridge) {
      postNative('historyAction', { action: 'clear', range });
    } else {
      state.history = [];
      renderHistory();
      window.__kestrelFeedback('history-feedback', 'Preview: history cleared.', 'ok');
    }
  });

  // Downloads controls
  document.getElementById('dl-search')?.addEventListener('input', () => renderDownloads());
  document.getElementById('btn-dl-open-folder')?.addEventListener('click', () => postNative('downloadAction', { action: 'openFolder' }));
  document.getElementById('btn-dl-choose-folder')?.addEventListener('click', () => postNative('downloadAction', { action: 'chooseFolder' }));
  document.getElementById('btn-dl-reset-folder')?.addEventListener('click', () => postNative('downloadAction', { action: 'resetFolder' }));
  document.getElementById('btn-dl-clear')?.addEventListener('click', () => postNative('downloadAction', { action: 'clearFinished' }));
  document.getElementById('dl-ask-before')?.addEventListener('change', (ev) => {
    postNative('downloadAction', { action: 'setAskBefore', enabled: Boolean(ev.target.checked) });
  });

  // Data & Storage Retention controls
  function sendRetentionPolicyUpdate() {
    const payload = {
      autoCleanEnabled: Boolean(document.getElementById('ret-enabled')?.checked),
      cacheRetentionDays: Number(document.getElementById('ret-cache-days')?.value || 0),
      downloadHistoryDays: Number(document.getElementById('ret-download-days')?.value || 0),
      historyRetentionDays: Number(document.getElementById('ret-history-days')?.value || 0),
      auditRetentionDays: Number(document.getElementById('ret-audit-days')?.value || 0),
      idleSiteDataDays: Number(document.getElementById('ret-site-days')?.value || 0),
      clearLogsOnQuit: Boolean(document.getElementById('ret-clear-quit')?.checked)
    };
    state.storage.policy = { ...state.storage.policy, ...payload };
    if (hasNativeBridge) postNative('setRetentionPolicy', payload);
    else window.__kestrelFeedback('data-feedback', 'Preview mode: retention policy updated.', 'ok');
    renderStorage();
  }

  ['ret-enabled', 'ret-cache-days', 'ret-download-days', 'ret-history-days', 'ret-audit-days', 'ret-site-days', 'ret-clear-quit'].forEach((id) => {
    document.getElementById(id)?.addEventListener('change', sendRetentionPolicyUpdate);
  });

  document.getElementById('btn-data-refresh')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('getStorageUsage');
    else window.__kestrelFeedback('data-feedback', 'Preview mode: storage usage refreshed.', 'ok');
  });

  document.getElementById('btn-data-run-retention')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('runRetentionNow');
    else window.__kestrelFeedback('data-feedback', 'Preview mode: auto-retention sweep complete.', 'ok');
  });

  document.getElementById('btn-data-clear')?.addEventListener('click', () => {
    const req = {
      range: document.getElementById('clear-range')?.value || 'allTime',
      allProfiles: (document.getElementById('clear-scope')?.value || 'current') === 'all',
      caches: Boolean(document.getElementById('clr-caches')?.checked),
      runtimeLogsAndClosedTabs: Boolean(document.getElementById('clr-logs')?.checked),
      history: Boolean(document.getElementById('clr-history')?.checked),
      downloadHistory: Boolean(document.getElementById('clr-downloads')?.checked),
      siteDataAndCookies: Boolean(document.getElementById('clr-sitedata')?.checked),
      downloadedFilters: Boolean(document.getElementById('clr-filters')?.checked),
      auditLog: Boolean(document.getElementById('clr-audit')?.checked)
    };
    if (!req.caches && !req.runtimeLogsAndClosedTabs && !req.history && !req.downloadHistory && !req.siteDataAndCookies && !req.downloadedFilters && !req.auditLog) {
      window.__kestrelFeedback('data-feedback', 'Select at least one category to delete.', 'warn');
      return;
    }
    if ((req.siteDataAndCookies || req.auditLog) && hasNativeBridge) {
      const warnParts = [];
      if (req.siteDataAndCookies) warnParts.push('sign you out of websites and clear site storage');
      if (req.auditLog) warnParts.push('permanently clear the full activity audit log');
      if (!window.confirm('This will ' + warnParts.join(' and ') + '. Continue?')) return;
    }
    if (hasNativeBridge) postNative('clearBrowsingData', req);
    else window.__kestrelFeedback('data-feedback', 'Preview mode: selected browsing data deleted.', 'ok');
  });

  document.getElementById('btn-update-filters')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('updateFilters');
    else {
      const el = document.getElementById('shield-test-result');
      if (el) el.textContent = 'Preview mode: downloads EasyList, EasyPrivacy, Peter Lowe, and cookie lists inside Kestrel.app.';
    }
  });

  document.getElementById('btn-run-pool')?.addEventListener('click', () => {
    const urls = document.getElementById('pool-urls').value;
    if (hasNativeBridge) postNative('runPool', { urls });
    else window.__kestrelFeedback('pool-result', 'Preview mode: runs up to 5 parallel fetches inside Kestrel.app.', 'ok');
  });

  document.getElementById('btn-save-ai-key')?.addEventListener('click', () => {
    const provider = document.getElementById('ai-provider').value;
    const apiKey = document.getElementById('ai-key').value.trim();
    document.getElementById('ai-key').value = '';
    if (hasNativeBridge) postNative('saveAIKey', { provider, apiKey });
    else window.__kestrelFeedback('ai-feedback', 'Preview mode: saves key securely in macOS Keychain.', 'ok');
  });

  document.getElementById('btn-triage-ai')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('triageAI');
    else window.__kestrelFeedback('ai-feedback', 'Preview mode: checks on-device Apple model and local Ollama.', 'ok');
  });

  document.getElementById('btn-export-vault')?.addEventListener('click', () => {
    const passphrase = document.getElementById('vault-pass').value;
    document.getElementById('vault-pass').value = '';
    if (passphrase.length < 8) {
      window.__kestrelFeedback('vault-feedback', 'Use a passphrase of at least 8 characters.', 'err');
      return;
    }
    if (hasNativeBridge) postNative('exportVault', { passphrase });
    else window.__kestrelFeedback('vault-feedback', 'Preview mode: encrypts profiles and bookmarks locally.', 'ok');
  });

  document.getElementById('btn-load-extension')?.addEventListener('click', () => {
    if (hasNativeBridge) postNative('loadExtension');
    else window.__kestrelFeedback('manifest-result', 'Preview mode: opens folder picker inside Kestrel.app.', 'warn');
  });

  // Boot
  if (!hasNativeBridge) {
    const ind = document.getElementById('sample-indicator');
    if (ind) ind.hidden = false;
  }
  const applyHashView = (notifyNative) => {
    const hashView = (location.hash || '').replace(/^#/, '');
    switchView(hashView || 'home', false, notifyNative);
  };
  window.addEventListener('hashchange', () => applyHashView(true));
  applyHashView(Boolean(location.hash));
  renderAll();
  postNative('ready');
})();
