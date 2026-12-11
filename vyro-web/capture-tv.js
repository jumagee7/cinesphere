// Drive headless Chrome via CDP: load the Flutter web app, enable semantics,
// click through guest sign-in + TV layout + Trakt dismiss, then screenshot.
const CDP_HTTP = 'http://127.0.0.1:9222';
const APP_URL = 'http://127.0.0.1:7357/';
const OUT = process.argv[2] || 'vyro-web/screenshots/tv-home.png';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));

async function getTarget() {
  for (let i = 0; i < 30; i++) {
    try {
      const res = await fetch(CDP_HTTP + '/json/list');
      const targets = await res.json();
      const page = targets.find(t => t.type === 'page');
      if (page) return page;
    } catch (_) {}
    await sleep(500);
  }
  throw new Error('no page target');
}

let msgId = 0;
const pending = new Map();
let ws;

function send(method, params = {}) {
  return new Promise((resolve, reject) => {
    const id = ++msgId;
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });
}

async function evaluate(expr) {
  const r = await send('Runtime.evaluate', {
    expression: expr, returnByValue: true, awaitPromise: true,
  });
  if (r.exceptionDetails) throw new Error('eval failed: ' + JSON.stringify(r.exceptionDetails).slice(0, 300));
  return r.result.value;
}

async function clickText(text, timeoutMs = 20000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const rect = await evaluate(`(() => {
      const nodes = document.querySelectorAll('flt-semantics');
      for (const n of nodes) {
        const label = (n.getAttribute('aria-label') || n.textContent || '').trim();
        if (label === ${JSON.stringify(text)} || label.startsWith(${JSON.stringify(text)})) {
          const r = n.getBoundingClientRect();
          if (r.width > 0 && r.height > 0) return {x: r.x + r.width/2, y: r.y + r.height/2, label};
        }
      }
      return null;
    })()`);
    if (rect) {
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: rect.x, y: rect.y, button: 'left', clickCount: 1 });
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: rect.x, y: rect.y, button: 'left', clickCount: 1 });
      console.log('clicked:', rect.label);
      return true;
    }
    await sleep(400);
  }
  throw new Error('button not found: ' + text);
}

async function waitFor(text, timeoutMs = 30000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const found = await evaluate(`document.body.innerText.includes(${JSON.stringify(text)})`);
    if (found) return true;
    await sleep(500);
  }
  return false;
}

(async () => {
  const target = await getTarget();
  ws = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  ws.onmessage = (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id && pending.has(msg.id)) {
      pending.get(msg.id).resolve(msg.result || {});
      pending.delete(msg.id);
    }
  };

  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', {
    width: 1600, height: 900, deviceScaleFactor: 1, mobile: false,
  });
  await send('Page.navigate', { url: APP_URL });
  await sleep(9000); // splash ~2.7s + sign-in render + content fetch

  // Enable Flutter semantics so buttons become DOM-queryable.
  await evaluate(`(() => { const p = document.querySelector('flt-semantics-placeholder'); if (p) p.click(); return !!p; })()`);
  await sleep(1000);

  if (await waitFor('Continue without signing in', 15000)) {
    await clickText('Continue without signing in');
    await sleep(4000);
    // Layout prompt
    if (await waitFor('Choose your layout', 10000)) {
      await clickText('Use the tv layout');
      await sleep(4000);
    }
    // Trakt onboarding prompt
    if (await waitFor('Skip and go to the app', 8000)) {
      await clickText('Skip and go to the app');
    } else if (await waitFor('Maybe later, go to the app', 3000)) {
      await clickText('Maybe later, go to the app');
    }
  }

  // Let home content (posters/rows) finish loading.
  await sleep(9000);

  const shot = await send('Page.captureScreenshot', { format: 'png' });
  const fs = await import('fs');
  fs.writeFileSync(OUT, Buffer.from(shot.data, 'base64'));
  console.log('saved', OUT);
  process.exit(0);
})().catch(e => { console.error('FAIL:', e.message); process.exit(1); });
