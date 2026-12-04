// Connection state machine for the web player. Pure functions, no DOM: tested with `node --test`.
//
// phases: idle -> connecting -> playing
//         connecting|playing --lost--> retrying --timer--> connecting
//         any --stop--> stopped ; any --unauthorized--> needsPairing
// A new connection always starts a fresh RTCPeerConnection, so audio queued before a drop is
// never played after reconnecting.

export const DEFAULTS = Object.freeze({ baseMs: 500, maxMs: 5000, factor: 2, busyMs: 5000 });

export function initial() {
  return { phase: 'idle', attempt: 0, reason: '' };
}

export function backoff(attempt, opts = DEFAULTS) {
  const n = Math.max(1, attempt);
  return Math.min(opts.maxMs, Math.round(opts.baseMs * Math.pow(opts.factor, n - 1)));
}

const active = (p) => p === 'connecting' || p === 'playing' || p === 'retrying';

// reduce(state, event) -> { state, effects }
// effects: 'connect' | 'teardown' | 'cancelTimer' | { timer: ms }
export function reduce(s, ev, opts = DEFAULTS) {
  switch (ev.type) {
    case 'start':
      if (active(s.phase)) return { state: s, effects: [] };
      return { state: { phase: 'connecting', attempt: 0, reason: '' }, effects: ['cancelTimer', 'connect'] };
    case 'connected':
      if (s.phase !== 'connecting') return { state: s, effects: [] };
      return { state: { phase: 'playing', attempt: 0, reason: '' }, effects: [] };
    case 'lost': {
      if (s.phase !== 'connecting' && s.phase !== 'playing') return { state: s, effects: [] };
      const attempt = s.attempt + 1;
      return {
        state: { phase: 'retrying', attempt, reason: ev.reason || 'lost' },
        effects: ['teardown', { timer: backoff(attempt, opts) }],
      };
    }
    case 'busy': {
      if (!active(s.phase)) return { state: s, effects: [] };
      return {
        state: { phase: 'retrying', attempt: s.attempt + 1, reason: 'busy' },
        effects: ['teardown', { timer: opts.busyMs }],
      };
    }
    case 'timer':
      if (s.phase !== 'retrying') return { state: s, effects: [] };
      return { state: { ...s, phase: 'connecting' }, effects: ['connect'] };
    case 'retryNow':
      if (s.phase === 'retrying') return { state: { ...s, phase: 'connecting' }, effects: ['cancelTimer', 'connect'] };
      if (s.phase === 'playing' || s.phase === 'connecting') {
        return { state: { phase: 'connecting', attempt: 0, reason: 'manual' }, effects: ['teardown', 'connect'] };
      }
      return reduce(s, { type: 'start' }, opts);
    case 'unauthorized':
      return { state: { phase: 'needsPairing', attempt: 0, reason: 'unauthorized' }, effects: ['cancelTimer', 'teardown'] };
    case 'stop':
      return { state: { phase: 'stopped', attempt: 0, reason: '' }, effects: ['cancelTimer', 'teardown'] };
    default:
      return { state: s, effects: [] };
  }
}
