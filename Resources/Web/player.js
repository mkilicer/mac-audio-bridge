// MacAudioBridge web player: pairs with the Mac, receives one WebRTC audio track and plays it.
// Receive-only: no microphone or camera is requested.
import { initial, reduce } from './reconnect.js';
import { enableStereo } from './sdp.js';

const $ = (id) => document.getElementById(id);
const audio = $('audio');
const ui = {
  dot: $('dot'), status: $('status'), detail: $('detail'), toggle: $('toggle'), unmute: $('unmute'),
  volume: $('volume'), volumeOut: $('volumeOut'), reconnect: $('reconnect'), host: $('host'),
  rtt: $('rtt'), jb: $('jb'), lost: $('lost'), concealed: $('concealed'), wake: $('wake'), wakeHint: $('wakeHint'),
  dim: $('dim'), dimButton: $('dimButton'),
};

let state = initial();
let paired = false;
let ws = null;
let pc = null;
let retryTimer = null;
let statsTimer = null;
let disconnectTimer = null;
let connectTimer = null;
let wakeLock = null;
let lastStats = null;

// Exposed for diagnostics and the automated browser test; holds no secrets.
window.__mab = {
  get state() { return state; }, get pc() { return pc; }, audio,
  // Exercises the same path as a dropped connection (used by scripts/e2e-browser.mjs).
  simulateDrop: () => dispatch({ type: 'lost', reason: 'test' }),
  keepAwake: () => ({ lock: !!wakeLock, video: !keepAwakeVideo.paused }),
};

function setStatus(kind, text, detail = '') {
  ui.dot.className = 'dot ' + kind;
  ui.status.textContent = text;
  ui.detail.textContent = detail;
}

function render() {
  const p = state.phase;
  if ('mediaSession' in navigator) {
    try { navigator.mediaSession.playbackState = p === 'playing' ? 'playing' : (p === 'stopped' || p === 'idle' ? 'none' : 'paused'); } catch {}
  }
  const running = p === 'connecting' || p === 'playing' || p === 'retrying';
  ui.toggle.disabled = !paired;
  ui.toggle.textContent = running ? 'Durdur' : 'Dinlemeye başla';
  ui.toggle.classList.toggle('stop', running);
  ui.reconnect.disabled = !paired || p === 'idle' || p === 'stopped';
  if (!paired || p === 'needsPairing') {
    setStatus('bad', 'Eşleşme gerekli', "Mac'teki menü çubuğu simgesinden QR kodu bu telefonla okut ya da bağlantıyı aç.");
    return;
  }
  switch (p) {
    case 'idle': setStatus('', 'Hazır', 'Başlatmak için düğmeye dokun.'); break;
    case 'connecting': setStatus('wait', 'Bağlanıyor…'); break;
    case 'playing': setStatus('ok', 'Çalıyor', "Mac'teki ses bu telefondan çıkıyor."); break;
    case 'retrying':
      setStatus('wait', 'Yeniden bağlanıyor…', state.reason === 'busy'
        ? "Başka bir cihaz bağlı. Mac'te alıcı sayısını artır ya da diğer cihazı durdur."
        : 'Bağlantı koptu, tekrar deneniyor (deneme ' + state.attempt + ').');
      break;
    case 'stopped': setStatus('', 'Durduruldu', 'Tekrar dinlemek için düğmeye dokun.'); break;
  }
}

function dispatch(ev) {
  const r = reduce(state, ev);
  state = r.state;
  if (state.phase === 'playing') clearTimeout(connectTimer);
  if (state.phase === 'needsPairing') setWakeLock(false); // nothing will play: let the screen turn off
  for (const fx of r.effects) {
    if (fx === 'connect') connect();
    else if (fx === 'teardown') teardown();
    else if (fx === 'cancelTimer') { clearTimeout(retryTimer); retryTimer = null; }
    else if (fx && fx.timer) { clearTimeout(retryTimer); retryTimer = setTimeout(() => dispatch({ type: 'timer' }), fx.timer); }
  }
  render();
}

async function checkSession() {
  try {
    const r = await fetch('/api/session', { credentials: 'same-origin', cache: 'no-store' });
    const s = await r.json();
    return !!s.paired;
  } catch {
    return null; // network problem: unknown
  }
}

async function pairFromFragment() {
  const m = location.hash.match(/[#&]t=([A-Za-z0-9_-]{16,64})/);
  if (!m) return;
  // Remove the token from the address bar and history right away.
  history.replaceState(null, '', location.pathname);
  try {
    const r = await fetch('/api/pair', {
      method: 'POST', credentials: 'same-origin', cache: 'no-store',
      headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ token: m[1] }),
    });
    if (r.ok) return;
    const e = await r.json().catch(() => ({}));
    const why = { expired: 'Kodun süresi dolmuş.', rate_limited: 'Çok fazla deneme yapıldı, bir dakika bekle.' }[e.error] || 'Kod geçersiz.';
    setStatus('bad', 'Eşleşilemedi', why + " Mac'teki QR kodu yeniden okut.");
  } catch {
    setStatus('bad', "Mac'e ulaşılamadı", 'Telefon ile Mac aynı Wi-Fi ağında mı?');
  }
}

function teardown() {
  clearTimeout(connectTimer);
  clearTimeout(disconnectTimer);
  clearInterval(statsTimer);
  statsTimer = null;
  lastStats = null;
  if (ws) {
    const w = ws; ws = null;
    w.onclose = w.onmessage = w.onerror = null;
    try { if (w.readyState === WebSocket.OPEN) w.send(JSON.stringify({ type: 'bye' })); } catch {}
    try { w.close(); } catch {}
  }
  if (pc) {
    const p = pc; pc = null;
    p.ontrack = p.onconnectionstatechange = null;
    try { p.close(); } catch {}
  }
  audio.srcObject = null;
  ui.unmute.classList.add('hidden');
}

function connect() {
  teardown();
  const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';
  const sock = new WebSocket(proto + location.host + '/ws');
  ws = sock;
  let gotOffer = false;
  // An unreachable Mac (asleep, other network) can keep a socket "connecting" for minutes.
  connectTimer = setTimeout(() => { if (sock === ws) dispatch({ type: 'lost', reason: 'timeout' }); }, 12000);
  sock.onmessage = async (e) => {
    if (sock !== ws) return;
    let m;
    try { m = JSON.parse(e.data); } catch { return; }
    if (m.type === 'offer') {
      gotOffer = true;
      try { await answer(sock, m.sdp); } catch (err) { console.warn(err); dispatch({ type: 'lost', reason: 'sdp' }); }
    } else if (m.type === 'error') {
      dispatch({ type: m.code === 'busy' ? 'busy' : 'lost', reason: m.code });
    }
  };
  sock.onclose = async () => {
    if (sock !== ws) return;
    if (!gotOffer) {
      const ok = await checkSession();
      if (sock !== ws) return;
      if (ok === false) { paired = false; dispatch({ type: 'unauthorized' }); return; }
    }
    dispatch({ type: 'lost', reason: 'signaling' });
  };
}

function waitIceGathering(p, ms) {
  if (p.iceGatheringState === 'complete') return Promise.resolve();
  return new Promise((resolve) => {
    const t = setTimeout(resolve, ms);
    p.addEventListener('icegatheringstatechange', () => {
      if (p.iceGatheringState === 'complete') { clearTimeout(t); resolve(); }
    });
  });
}

async function answer(sock, sdp) {
  const p = new RTCPeerConnection({ iceServers: [], bundlePolicy: 'max-bundle' });
  pc = p;
  p.ontrack = (ev) => {
    if (p !== pc) return;
    // Ask for the smallest jitter buffer the browser allows (it still adapts to the network).
    try { ev.receiver.jitterBufferTarget = 0; } catch {}
    try { ev.receiver.playoutDelayHint = 0; } catch {}
    audio.srcObject = ev.streams[0] || new MediaStream([ev.track]);
    play();
  };
  p.onconnectionstatechange = () => {
    if (p !== pc) return;
    const s = p.connectionState;
    clearTimeout(disconnectTimer);
    if (s === 'connected') {
      dispatch({ type: 'connected' });
      if (!statsTimer) statsTimer = setInterval(collectStats, 2000);
    } else if (s === 'failed' || s === 'closed') {
      dispatch({ type: 'lost', reason: 'ice' });
    } else if (s === 'disconnected') {
      disconnectTimer = setTimeout(() => { if (p === pc && p.connectionState !== 'connected') dispatch({ type: 'lost', reason: 'ice' }); }, 2500);
    }
  };
  await p.setRemoteDescription({ type: 'offer', sdp });
  const ans = await p.createAnswer();
  await p.setLocalDescription({ type: 'answer', sdp: enableStereo(ans.sdp) });
  await waitIceGathering(p, 1500);
  if (sock !== ws || p !== pc) return;
  sock.send(JSON.stringify({ type: 'answer', sdp: p.localDescription.sdp }));
}

function play() {
  audio.volume = ui.volume.value / 100;
  const r = audio.play();
  if (r && r.catch) {
    r.then(() => ui.unmute.classList.add('hidden')).catch(() => ui.unmute.classList.remove('hidden'));
  }
}

const fmtMs = (v) => (v == null || !isFinite(v) ? '–' : Math.round(v) + ' ms');

async function collectStats() {
  if (!pc) return;
  let report;
  try { report = await pc.getStats(); } catch { return; }
  let inbound = null;
  let pair = null;
  report.forEach((s) => {
    if (s.type === 'inbound-rtp' && s.kind === 'audio') inbound = s;
    if (s.type === 'candidate-pair' && s.nominated && s.state === 'succeeded') pair = s;
  });
  const out = { rttMs: pair && pair.currentRoundTripTime != null ? pair.currentRoundTripTime * 1000 : null };
  if (inbound) {
    const prev = lastStats;
    const dDelay = prev ? inbound.jitterBufferDelay - prev.jitterBufferDelay : inbound.jitterBufferDelay;
    const dCount = prev ? inbound.jitterBufferEmittedCount - prev.jitterBufferEmittedCount : inbound.jitterBufferEmittedCount;
    out.jitterBufferMs = dCount > 0 ? (dDelay / dCount) * 1000 : null;
    out.packetsLost = inbound.packetsLost || 0;
    out.packetsReceived = inbound.packetsReceived || 0;
    out.concealedPct = inbound.totalSamplesReceived ? (100 * (inbound.concealedSamples || 0)) / inbound.totalSamplesReceived : 0;
    out.audioLevel = inbound.audioLevel || 0;
    lastStats = { jitterBufferDelay: inbound.jitterBufferDelay, jitterBufferEmittedCount: inbound.jitterBufferEmittedCount };
  }
  out.volume = audio.volume;
  ui.rtt.textContent = fmtMs(out.rttMs);
  ui.jb.textContent = fmtMs(out.jitterBufferMs);
  ui.lost.textContent = out.packetsReceived != null ? `${out.packetsLost} / ${out.packetsReceived}` : '–';
  ui.concealed.textContent = out.concealedPct != null ? out.concealedPct.toFixed(2) + ' %' : '–';
  window.__mab.lastStats = out;
  if (ws && ws.readyState === WebSocket.OPEN) {
    try { ws.send(JSON.stringify({ type: 'stats', stats: out })); } catch {}
  }
}

// Keeping the screen on. Android may stop a page's audio once the screen turns off, so this is on
// by default. The Wake Lock API needs HTTPS; on this plain-HTTP LAN page a tiny looping black
// video with a silent audio track is played instead (Android keeps the screen on during video).
const keepAwakeVideo = (() => {
  const v = document.createElement('video');
  v.src = '/keepawake.mp4';
  v.loop = true;
  v.playsInline = true;
  v.setAttribute('playsinline', '');
  v.setAttribute('aria-hidden', 'true');
  v.className = 'keepawake';
  document.body.appendChild(v);
  return v;
})();

async function setWakeLock(on) {
  ui.wakeHint.textContent = '';
  if ('wakeLock' in navigator) {
    try {
      if (on && !wakeLock) {
        wakeLock = await navigator.wakeLock.request('screen');
        wakeLock.addEventListener('release', () => { wakeLock = null; });
      } else if (!on && wakeLock) {
        await wakeLock.release();
        wakeLock = null;
      }
      return;
    } catch {
      // fall through to the video method
    }
  }
  if (on) {
    try { await keepAwakeVideo.play(); } catch (e) {
      ui.wakeHint.textContent = 'Ekran açık tutulamadı. Telefonun ekran zaman aşımını uzatabilirsin.';
    }
  } else {
    keepAwakeVideo.pause();
  }
}

// Media Session: shows a playback notification and lets Chrome treat the page as a media
// player, which helps it keep playing when the page is not in front.
function setupMediaSession() {
  if (!('mediaSession' in navigator)) return;
  try {
    navigator.mediaSession.metadata = new MediaMetadata({ title: "Mac'ten canlı ses", artist: 'Mac Ses Köprüsü' });
    navigator.mediaSession.setActionHandler('play', () => { if (state.phase !== 'playing') ui.toggle.click(); else play(); });
    navigator.mediaSession.setActionHandler('pause', () => { if (state.phase === 'playing') ui.toggle.click(); });
    navigator.mediaSession.setActionHandler('stop', () => { if (state.phase === 'playing') ui.toggle.click(); });
  } catch {}
}

function setDim(on) {
  ui.dim.classList.toggle('hidden', !on);
}

function setupUI() {
  ui.host.textContent = location.host;
  const raw = localStorage.getItem('mab.volume');
  const saved = Number(raw);
  if (raw !== null && saved >= 0 && saved <= 100) ui.volume.value = saved;
  ui.volumeOut.textContent = ui.volume.value + '%';
  audio.volume = ui.volume.value / 100;

  ui.toggle.addEventListener('click', () => {
    const running = ['connecting', 'playing', 'retrying'].includes(state.phase);
    if (running) {
      dispatch({ type: 'stop' });
      setWakeLock(false);
      setDim(false);
    } else {
      // The tap is the user gesture that lets the page play sound later (autoplay policy).
      audio.play().catch(() => {});
      dispatch({ type: 'start' });
      if (ui.wake.checked) setWakeLock(true);
    }
  });
  ui.unmute.addEventListener('click', play);
  ui.reconnect.addEventListener('click', () => dispatch({ type: 'retryNow' }));
  ui.volume.addEventListener('input', () => {
    audio.volume = ui.volume.value / 100;
    ui.volumeOut.textContent = ui.volume.value + '%';
    localStorage.setItem('mab.volume', ui.volume.value);
  });

  const savedWake = localStorage.getItem('mab.keepAwake');
  ui.wake.checked = savedWake === null ? true : savedWake === '1';
  ui.wake.addEventListener('change', () => {
    localStorage.setItem('mab.keepAwake', ui.wake.checked ? '1' : '0');
    const running = ['connecting', 'playing', 'retrying'].includes(state.phase);
    setWakeLock(ui.wake.checked && running);
  });
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState !== 'visible') return;
    const running = ['connecting', 'playing', 'retrying'].includes(state.phase);
    if (ui.wake.checked && running) setWakeLock(true);
    // Coming back to the page: make sure sound is playing again.
    if (state.phase === 'playing' && audio.paused) play();
  });
  ui.dimButton.addEventListener('click', () => setDim(true));
  ui.dim.addEventListener('click', () => setDim(false));
  setupMediaSession();
  window.addEventListener('online', () => { if (state.phase === 'retrying') dispatch({ type: 'retryNow' }); });
  window.addEventListener('pagehide', () => teardown());
  // Back from the browser's page cache: the connection was closed on the way out.
  window.addEventListener('pageshow', (e) => {
    if (e.persisted && ['connecting', 'playing', 'retrying'].includes(state.phase)) dispatch({ type: 'retryNow' });
  });
  // A new QR code opened in this same tab only changes the fragment; reload to pair with it.
  window.addEventListener('hashchange', () => { if (/[#&]t=/.test(location.hash)) location.reload(); });
}

async function boot() {
  setupUI();
  if (!window.RTCPeerConnection) {
    setStatus('bad', 'Tarayıcı desteklemiyor', 'Android için Chrome kullan.');
    return;
  }
  await pairFromFragment();
  const ok = await checkSession();
  paired = ok === true;
  if (ok === null) {
    setStatus('bad', "Mac'e ulaşılamadı", 'Telefon ile Mac aynı Wi-Fi ağında mı? Mac uygulamasında yayın açık mı?');
    ui.toggle.disabled = true;
    return;
  }
  if (!paired && ui.status.textContent === 'Eşleşilemedi') { ui.toggle.disabled = true; return; }
  render();
}

boot();
