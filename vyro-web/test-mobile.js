// Mobile-viewport check for the Vyro site via CDP (Edge/Chrome headless).
// Usage: node test-mobile.js <url> <out.png>
const CDP_HTTP = 'http://127.0.0.1:9223';
const URL_ = process.argv[2] || 'http://127.0.0.1:8899/';
const OUT = process.argv[3] || 'vyro-web/test-mobile.png';
const sleep = (ms) => new Promise(r => setTimeout(r, ms));

async function getTarget() {
  for (let i = 0; i < 40; i++) {
    try {
      const res = await fetch(CDP_HTTP + '/json/list');
      const page = (await res.json()).find(t => t.type === 'page');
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
  const r = await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true });
  if (r.exceptionDetails) throw new Error('eval: ' + JSON.stringify(r.exceptionDetails).slice(0, 300));
  return r.result.value;
}

const target = await getTarget();
ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise(r => ws.onopen = r);
ws.onmessage = (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id).resolve(m.result); pending.delete(m.id); }
};

await send('Page.enable');
await send('Runtime.enable');
const W = parseInt(process.argv[4] || '390', 10);
await send('Emulation.setDeviceMetricsOverride', {
  width: W, height: 844, deviceScaleFactor: 2, mobile: true,
});
await send('Page.navigate', { url: URL_ });
await sleep(3000);
// scroll through the whole page so lazy images load, then measure
await evaluate(`(async () => {
  const h = document.documentElement.scrollHeight;
  for (let y = 0; y <= h; y += 400) { window.scrollTo(0, y); await new Promise(r => setTimeout(r, 120)); }
  window.scrollTo(0, 0);
})()`);
await sleep(1500);

const report = await evaluate(`(() => {
  const de = document.documentElement;
  const over = [];
  for (const el of document.querySelectorAll('body *')) {
    const r = el.getBoundingClientRect();
    if (r.width > 0 && (r.right > window.innerWidth + 1 || r.left < -1)) {
      over.push({tag: el.tagName, cls: (el.className||'').toString().slice(0,60),
                 left: Math.round(r.left), right: Math.round(r.right), w: Math.round(r.width)});
      if (over.length > 15) break;
    }
  }
  return {
    innerWidth: window.innerWidth,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: document.body.scrollWidth,
    overflowing: over,
  };
})()`);
console.log(JSON.stringify(report, null, 2));

const shot = await send('Page.captureScreenshot', { format: 'png' });
const { writeFileSync } = await import('fs');
writeFileSync(OUT, Buffer.from(shot.data, 'base64'));
console.log('saved', OUT);
process.exit(0);
