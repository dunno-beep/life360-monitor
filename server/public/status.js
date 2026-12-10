(() => {
  const bar = document.createElement('div');
  bar.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:99999;font:12px/1.5 system-ui,sans-serif;padding:6px 10px;background:#15181c;color:#e8eaed;display:flex;gap:12px;align-items:center;box-shadow:0 1px 4px rgba(0,0,0,.6)';
  const dot = document.createElement('span');
  dot.style.cssText = 'width:9px;height:9px;border-radius:50%;background:#888;flex:0 0 auto';
  const txt = document.createElement('span');
  txt.textContent = 'checking…';
  txt.style.flex = '1 1 auto';
  const meta = document.createElement('span');
  meta.style.cssText = 'opacity:.65;white-space:nowrap';
  const list = document.createElement('div');
  list.style.cssText = 'position:fixed;top:31px;left:0;right:0;z-index:99998;font:12px/1.5 system-ui,sans-serif;padding:0 10px;background:#15181c;color:#fca5a5';
  const banner = document.createElement('div');
  banner.style.cssText = 'position:fixed;top:31px;left:0;right:0;z-index:99998;display:none;padding:8px 10px;background:#7f1d1d;color:#fff;font:13px/1.4 system-ui,sans-serif';
  bar.append(dot, txt, meta);
  document.documentElement.appendChild(bar);
  document.documentElement.appendChild(list);
  document.documentElement.appendChild(banner);
  document.body.style.paddingTop = '34px';

  let fails = 0, seenUp = 0, lastOk = 0;

  function paint(state, j) {
    if (state === 'ok') {
      dot.style.background = '#16a34a';
      txt.textContent = 'relay up · device connected';
      banner.style.display = 'none';
    } else if (state === 'nodevice') {
      dot.style.background = '#f59e0b';
      txt.textContent = 'relay up · no device connected';
      banner.style.display = 'block';
      banner.textContent = 'No device connected. Open the app on the iPhone, or check that Tailscale is running on both phones.';
    } else {
      dot.style.background = '#dc2626';
      txt.textContent = 'relay unreachable';
      banner.style.display = 'block';
      banner.textContent = 'Cannot reach the relay on this device. If the relay moved, reload this page from the new address.';
    }
    if (j && j.health) {
      const bad = Object.keys(j.health).filter(k => j.health[k] !== '');
      list.textContent = '';
      bad.forEach(k => { const d = document.createElement('div'); d.textContent = '\u26a0 ' + k + ': ' + j.health[k]; list.appendChild(d); });
    } else { list.innerHTML = ''; }
    if (j) {
      const age = j.up && j.up !== '0' ? Math.round((Date.now() - Number(j.up)) / 1000) + 's' : '--';
      meta.textContent = (j.viewers ? 'viewers ' + j.viewers + ' · ' : '') + 'clips ' + Math.round((j.clipsBytes || 0) / 1048576) + ' MB · last ' + age;
      if (j.up !== '0') seenUp = Date.now();
    }
  }

  async function tick() {
    try {
      let t = '';
      try { t = localStorage.getItem('l360.tok') || ''; } catch (e) {}
      if (!t && window.Android && window.Android.token) t = window.Android.token();
      const base = location.protocol === 'file:' ? 'http://127.0.0.1:8080' : '';
      const r = await fetch(base + '/health' + (t ? '?t=' + encodeURIComponent(t) : ''), { cache: 'no-store' });
      if (!r.ok) throw new Error(r.status);
      const j = await r.json();
      fails = 0; lastOk = Date.now();
      paint(j.device ? 'ok' : 'nodevice', j);
    } catch (e) {
      fails++;
      if (fails >= 2) paint('down', null);
    }
    if (seenUp && Date.now() - seenUp > 120000) {
      banner.style.display = 'block';
      banner.textContent = 'No message from the device in over two minutes. It may be suspended.';
    }
  }

  paint('down', null);
  tick();
  setInterval(tick, 5000);
})();
