import test from 'node:test';
import assert from 'node:assert/strict';
import { initial, reduce, backoff, DEFAULTS } from '../../Resources/Web/reconnect.js';
import { enableStereo, opusPayloadType } from '../../Resources/Web/sdp.js';

const run = (events) => events.reduce((acc, ev) => {
  const r = reduce(acc.state, ev);
  return { state: r.state, effects: [...acc.effects, ...r.effects] };
}, { state: initial(), effects: [] });

test('start connects, connected plays', () => {
  const r = run([{ type: 'start' }, { type: 'connected' }]);
  assert.equal(r.state.phase, 'playing');
  assert.ok(r.effects.includes('connect'));
});

test('double start does not open a second connection', () => {
  const r = run([{ type: 'start' }, { type: 'start' }]);
  assert.equal(r.effects.filter((e) => e === 'connect').length, 1);
});

test('lost connection tears down and retries with backoff', () => {
  let s = run([{ type: 'start' }, { type: 'connected' }]).state;
  const delays = [];
  for (let i = 0; i < 6; i++) {
    const r = reduce(s, { type: 'lost' });
    assert.equal(r.state.phase, 'retrying');
    assert.equal(r.effects[0], 'teardown', 'old peer connection must be dropped before retrying');
    delays.push(r.effects[1].timer);
    s = reduce(r.state, { type: 'timer' }).state;
    assert.equal(s.phase, 'connecting');
  }
  assert.deepEqual(delays, [500, 1000, 2000, 4000, 5000, 5000]);
});

test('successful reconnect resets the attempt counter', () => {
  const r = run([{ type: 'start' }, { type: 'lost' }, { type: 'timer' }, { type: 'connected' }]);
  assert.equal(r.state.phase, 'playing');
  assert.equal(r.state.attempt, 0);
});

test('stop cancels timers and ignores late events', () => {
  const r = run([{ type: 'start' }, { type: 'lost' }, { type: 'stop' }, { type: 'timer' }, { type: 'connected' }, { type: 'lost' }]);
  assert.equal(r.state.phase, 'stopped');
  const afterStop = r.effects.slice(r.effects.lastIndexOf('cancelTimer') + 1);
  assert.ok(!afterStop.includes('connect'));
});

test('busy waits longer, unauthorized stops retrying', () => {
  let r = reduce(run([{ type: 'start' }]).state, { type: 'busy' });
  assert.equal(r.state.reason, 'busy');
  assert.equal(r.effects[1].timer, DEFAULTS.busyMs);
  r = reduce(r.state, { type: 'unauthorized' });
  assert.equal(r.state.phase, 'needsPairing');
  assert.equal(reduce(r.state, { type: 'timer' }).state.phase, 'needsPairing');
});

test('manual retry from playing reconnects immediately', () => {
  const r = reduce(run([{ type: 'start' }, { type: 'connected' }]).state, { type: 'retryNow' });
  assert.deepEqual(r.effects, ['teardown', 'connect']);
});

test('backoff bounds', () => {
  assert.equal(backoff(0), 500);
  assert.equal(backoff(100), 5000);
});

const answer = [
  'v=0', 'o=- 1 2 IN IP4 127.0.0.1', 's=-', 't=0 0', 'm=audio 9 UDP/TLS/RTP/SAVPF 111 0',
  'a=rtpmap:111 opus/48000/2', 'a=fmtp:111 minptime=10;useinbandfec=1;stereo=0', 'a=rtpmap:0 PCMU/8000', '',
].join('\r\n');

test('enableStereo rewrites the opus fmtp line', () => {
  const out = enableStereo(answer);
  assert.equal(opusPayloadType(out), '111');
  assert.match(out, /a=fmtp:111 minptime=10;useinbandfec=1;stereo=1;sprop-stereo=1\r\n/);
  assert.doesNotMatch(out, /stereo=0/);
  assert.ok(out.endsWith('\r\n'));
});

test('enableStereo adds fmtp when missing and leaves non-opus SDP alone', () => {
  const noFmtp = answer.replace('a=fmtp:111 minptime=10;useinbandfec=1;stereo=0\r\n', '');
  assert.match(enableStereo(noFmtp), /a=rtpmap:111 opus\/48000\/2\r\na=fmtp:111 stereo=1;sprop-stereo=1/);
  const pcmu = 'v=0\r\nm=audio 9 RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n';
  assert.equal(enableStereo(pcmu), pcmu);
});
