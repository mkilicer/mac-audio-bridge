// Flash + click once per second. The flash and the click are scheduled for the same moment:
// the click on the AudioContext clock, the flash on the next animation frame after it.
const flash = document.getElementById('flash');
const count = document.getElementById('count');
let ctx = null;
let timer = null;
let n = 0;

function click(at) {
  const osc = ctx.createOscillator();
  const gain = ctx.createGain();
  osc.frequency.value = 2000;
  gain.gain.setValueAtTime(0, at);
  gain.gain.linearRampToValueAtTime(0.9, at + 0.001);
  gain.gain.exponentialRampToValueAtTime(0.001, at + 0.03);
  osc.connect(gain).connect(ctx.destination);
  osc.start(at);
  osc.stop(at + 0.04);
}

function schedule() {
  // outputLatency: how much later than currentTime the Mac actually emits the sound.
  const lead = 0.1;
  const at = ctx.currentTime + lead;
  click(at);
  const waitMs = (lead - (ctx.outputLatency || 0)) * 1000;
  setTimeout(() => requestAnimationFrame(() => {
    flash.style.opacity = '1';
    count.textContent = String(++n);
    setTimeout(() => { flash.style.opacity = '0'; }, 80);
  }), Math.max(0, waitMs));
}

document.getElementById('start').addEventListener('click', async () => {
  ctx = ctx || new AudioContext({ latencyHint: 'interactive' });
  await ctx.resume();
  clearInterval(timer);
  timer = setInterval(schedule, 1000);
});
document.getElementById('stop').addEventListener('click', () => { clearInterval(timer); timer = null; });
