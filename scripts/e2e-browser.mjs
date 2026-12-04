#!/usr/bin/env node
// End-to-end test: Mac side (abtool serve, or the app via --url-file) -> mab-transport ->
// headless Chrome running the real web player. Checks that audio actually arrives, is stereo
// (left-only tone stays on the left), has the right pitch, survives a reconnect, and stops.
//
//   node scripts/e2e-browser.mjs --abtool PATH --transport PATH        synthetic tone (default)
//   node scripts/e2e-browser.mjs --url-file FILE [--freq 1000]         an already running app
//
// Chrome is driven over the DevTools protocol with Node's built-in WebSocket (no npm packages).
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const args = process.argv.slice(2);
const opt = (name, def) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : def; };
const urlFile = opt('--url-file');
const realMode = !!urlFile;
const freq = Number(opt('--freq', realMode ? '1000' : '440'));
const minRms = realMode ? 0.002 : 0.1;
const chrome = opt('--chrome', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome');

const results = [];
function check(name, ok, detail = '') {
  results.push({ name, ok, detail });
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? '  (' + detail + ')' : ''}`);
}

async function waitFor(fn, ms, step = 100) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const v = await fn();
    if (v) return v;
    await sleep(step);
  }
  return null;
}

// --- Mac side ---------------------------------------------------------------------------
let server = null;
let url = null;
if (realMode) {
  url = await waitFor(() => existsSync(urlFile) && readFileSync(urlFile, 'utf8').trim(), 20000, 250);
} else {
  const port = String(20000 + Math.floor(Math.random() * 20000));
  server = spawn(opt('--abtool'), ['serve', '--tone', '--left-only', '--loopback', '--port', port,
    '--transport', opt('--transport'), '--web', opt('--web', 'Resources/Web')], { stdio: ['ignore', 'pipe', 'inherit'] });
  url = await new Promise((resolve) => {
    let buf = '';
    const t = setTimeout(() => resolve(null), 15000);
    server.stdout.on('data', (d) => {
      buf += d;
      for (const line of buf.split('\n')) {
        try { const m = JSON.parse(line); if (m.event === 'url') { clearTimeout(t); resolve(m.url); } } catch {}
      }
    });
  });
}
check('Mac side printed a pairing URL', !!url, url ? url.replace(/#t=.*/, '#t=…') : 'no URL');
if (!url) finish();

// --- Chrome -------------------------------------------------------------------------------
const profile = mkdtempSync(join(tmpdir(), 'mab-chrome-'));
const browser = spawn(chrome, ['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`,
  '--no-first-run', '--no-default-browser-check', '--autoplay-policy=user-gesture-required',
  // Muted: the test analyses the stream in the page and needs no speaker. In real-capture mode
  // the tap would otherwise also record Chrome's own playback and feed it back.
  '--mute-audio', 'about:blank'],
  { stdio: 'ignore' });
const portFile = join(profile, 'DevToolsActivePort');
const devPort = await waitFor(() => existsSync(portFile) && readFileSync(portFile, 'utf8').split('\n')[0], 15000);
const targets = await (await fetch(`http://127.0.0.1:${devPort}/json/list`)).json();
const page = targets.find((t) => t.type === 'page');
const ws = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r, { once: true }));
let msgId = 0;
const pending = new Map();
ws.addEventListener('message', (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
});
const cdp = (method, params = {}) => new Promise((resolve) => {
  const id = ++msgId;
  pending.set(id, resolve);
  ws.send(JSON.stringify({ id, method, params }));
});
async function evaluate(expr, userGesture = false) {
  const r = await cdp('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true, userGesture });
  if (r.result?.exceptionDetails) throw new Error(r.result.exceptionDetails.exception?.description || 'eval failed');
  return r.result?.result?.value;
}

// In-page helpers: received audio analysis (Web Audio on the playing stream) and WebRTC stats.
const helpers = `
window.__t = {
  async analyse() {
    const a = window.__mab.audio;
    const ctx = window.__tctx || (window.__tctx = new AudioContext());
    await ctx.resume();
    const src = ctx.createMediaStreamSource(a.srcObject);
    const split = ctx.createChannelSplitter(2);
    const L = ctx.createAnalyser(), R = ctx.createAnalyser();
    L.fftSize = R.fftSize = 32768;
    src.connect(split); split.connect(L, 0); split.connect(R, 1);
    await new Promise(r => setTimeout(r, 900));
    const l = new Float32Array(L.fftSize), r = new Float32Array(R.fftSize);
    L.getFloatTimeDomainData(l); R.getFloatTimeDomainData(r);
    src.disconnect();
    const rms = x => Math.sqrt(x.reduce((s, v) => s + v * v, 0) / x.length);
    let zc = 0; for (let i = 1; i < l.length; i++) if ((l[i - 1] < 0) !== (l[i] < 0)) zc++;
    return { rmsL: rms(l), rmsR: rms(r), pitch: zc / 2 / (l.length / ctx.sampleRate) };
  },
  async stats() {
    const pc = window.__mab.pc; if (!pc) return null;
    const out = {};
    (await pc.getStats()).forEach(s => {
      if (s.type === 'inbound-rtp' && s.kind === 'audio') Object.assign(out, { received: s.packetsReceived, lost: s.packetsLost,
        jbDelay: s.jitterBufferDelay, jbCount: s.jitterBufferEmittedCount, codecId: s.codecId });
      if (s.type === 'codec') out['codec_' + s.id] = { mime: s.mimeType, fmtp: s.sdpFmtpLine, channels: s.channels };
    });
    out.codec = out['codec_' + out.codecId];
    return out;
  },
};`;

await cdp('Runtime.enable');
await cdp('Page.enable');
await cdp('Page.navigate', { url });
const ready = await waitFor(() => evaluate(`!!window.__mab && !document.getElementById('toggle').disabled`).catch(() => false), 10000);
check('page paired with the token and enabled Start', !!ready, await evaluate(`document.getElementById('status').textContent`).catch(() => ''));
check('token removed from the address bar', (await evaluate('location.hash')) === '');
await evaluate(helpers);

await evaluate(`document.getElementById('toggle').click()`, true);
const playing = await waitFor(() => evaluate(`window.__mab.state.phase === 'playing'`), 10000);
check('WebRTC connected and playing', !!playing, await evaluate('window.__mab.state.phase'));
await sleep(500);
check('audio element is playing (not blocked by autoplay)', (await evaluate('window.__mab.audio.paused')) === false);

const ka = await evaluate('window.__mab.keepAwake()');
check('screen kept on while playing (wake lock or video)', ka.lock || ka.video, JSON.stringify(ka));

const st = await waitFor(async () => { const s = await evaluate('__t.stats()'); return s && s.received > 120 ? s : null; }, 10000);
check('packets received > 120', !!st, st ? `received=${st.received} lost=${st.lost}` : 'none');
check('Opus negotiated as stereo (stereo=1)', !!st?.codec && /opus/i.test(st.codec.mime) && /stereo=1/.test(st.codec.fmtp || ''),
  st?.codec ? `${st.codec.mime} ${st.codec.fmtp}` : '');

const a1 = await evaluate('__t.analyse()');
check(`left channel carries the tone (rms > ${minRms})`, a1.rmsL > minRms, `rmsL=${a1.rmsL.toFixed(4)}`);
check('right channel stays silent (< left/30)', a1.rmsR < a1.rmsL / 30, `rmsR=${a1.rmsR.toFixed(5)}`);
check(`pitch is ${freq} Hz ±3%`, Math.abs(a1.pitch - freq) / freq < 0.03, `${a1.pitch.toFixed(1)} Hz`);

const oldPc = await evaluate('window.__mab.pc && window.__mab.pc.localDescription.sdp.length');
await evaluate(`window.__oldPc = window.__mab.pc; window.__mab.simulateDrop()`);
const reconnected = await waitFor(() => evaluate(`window.__mab.state.phase === 'playing' && window.__mab.pc !== window.__oldPc`), 15000);
check('reconnects with a new peer connection after a drop', !!reconnected && !!oldPc, await evaluate('window.__mab.state.phase'));
await sleep(1500);
const a2 = await evaluate('__t.analyse()');
check('live audio after reconnect', a2.rmsL > minRms, `rmsL=${a2.rmsL.toFixed(4)}`);

await sleep(2000);
const s1 = await evaluate('__t.stats()');
await sleep(3000);
const s2 = await evaluate('__t.stats()');
const jb = s1 && s2 && s2.jbCount > s1.jbCount ? ((s2.jbDelay - s1.jbDelay) / (s2.jbCount - s1.jbCount)) * 1000 : NaN;
check('no growing backlog (browser jitter buffer < 150 ms)', jb < 150, `jitter buffer ${jb.toFixed(1)} ms`);

await evaluate(`document.getElementById('toggle').click()`, true);
const stopped = await waitFor(() => evaluate(`window.__mab.state.phase === 'stopped' && !window.__mab.pc`), 5000);
check('Stop closes the connection', !!stopped);

finish();

function finish() {
  try { ws?.close(); } catch {}
  try { browser?.kill(); } catch {}
  try { server?.kill('SIGINT'); } catch {}
  try { rmSync(profile, { recursive: true, force: true }); } catch {}
  const failed = results.filter((r) => !r.ok).length;
  console.log(`\n${results.length - failed}/${results.length} checks passed`);
  process.exit(failed ? 1 : 0);
}
