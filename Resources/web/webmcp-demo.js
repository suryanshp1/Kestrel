(() => {
  let retries = 0;
  function boot() {
    const status = document.getElementById('status');
    const list = document.getElementById('tools-list');
    if (!document.modelContext || typeof document.modelContext.registerTool !== 'function') {
      if (retries < 10) {
        retries += 1;
        setTimeout(boot, 50);
        return;
      }
      status.textContent = 'WebMCP runtime unavailable outside Kestrel WKWebView.';
      status.className = 'k-feedback k-feedback-warn';
      return;
    }
    document.modelContext.registerTool({
      name: 'estimate_token_savings',
      description: 'Compare screenshot loop tokens vs AXTree and WebMCP tool calls.',
      inputSchema: { type: 'object', properties: { steps: { type: 'number' } }, required: ['steps'] },
      execute: async ({ steps }) => {
        const n = Math.max(1, Number(steps || 10));
        const screenshot_tokens = n * 1500;
        const axtree_tokens = n * 120;
        const webmcp_tokens = n * 45;
        return {
          steps: n,
          screenshot_tokens,
          axtree_tokens,
          webmcp_tokens,
          savings_vs_vision: (screenshot_tokens / webmcp_tokens).toFixed(1) + 'x modeled',
          axtree_savings_vs_vision: (screenshot_tokens / axtree_tokens).toFixed(1) + 'x modeled'
        };
      }
    });
    document.modelContext.registerTool({
      name: 'workspace_info',
      description: 'Return same-origin page metadata for this demo tab.',
      inputSchema: { type: 'object', properties: {} },
      execute: async () => ({ title: document.title, origin: location.origin, url: location.href })
    });
    const tools = document.modelContext.listTools();
    status.textContent = 'Registered ' + tools.length + ' same-origin WebMCP tools.';
    list.innerHTML = '';
    tools.forEach((t) => {
      const row = document.createElement('div');
      row.className = 'k-row';
      const head = document.createElement('div');
      head.className = 'k-row-head k-row-head-3';
      const title = document.createElement('div');
      title.className = 'k-row-title';
      title.textContent = t.name;
      const sub = document.createElement('div');
      sub.className = 'k-row-sub';
      sub.textContent = t.description;
      const st = document.createElement('div');
      st.className = 'k-state k-state-ok';
      st.textContent = 'Registered';
      head.appendChild(title);
      head.appendChild(sub);
      head.appendChild(st);
      row.appendChild(head);
      list.appendChild(row);
    });
    const historyList = document.getElementById('history-list');
    let calls = 0;
    document.getElementById('calc-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const steps = Number(document.getElementById('calc-steps').value || 10);
      const out = await document.modelContext.invokeTool('estimate_token_savings', { steps });
      document.getElementById('calc-out').textContent = JSON.stringify(out, null, 2);
      calls += 1;
      if (calls === 1) historyList.innerHTML = '';
      const row = document.createElement('div');
      row.className = 'k-row';
      const head = document.createElement('div');
      head.className = 'k-row-head k-row-head-3';
      const title = document.createElement('div');
      title.className = 'k-row-title k-mono';
      title.textContent = 'estimate_token_savings';
      const sub = document.createElement('div');
      sub.className = 'k-row-sub';
      sub.textContent = 'steps=' + steps;
      const st = document.createElement('div');
      st.className = 'k-state k-state-ok';
      st.textContent = 'OK';
      const tok = document.createElement('span');
      tok.className = 'k-note k-mono';
      tok.textContent = out.webmcp_tokens + ' tok';
      head.append(title, sub, st, tok);
      row.appendChild(head);
      historyList.prepend(row);
    });
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot, { once: true });
  } else {
    boot();
  }
})();
