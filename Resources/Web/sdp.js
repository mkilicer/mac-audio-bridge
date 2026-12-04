// SDP helpers. Chrome decodes Opus as mono unless its own answer says stereo=1.

export function opusPayloadType(sdp) {
  const m = sdp.match(/^a=rtpmap:(\d+) opus\/48000\/2\r?$/im);
  return m ? m[1] : null;
}

export function enableStereo(sdp) {
  const pt = opusPayloadType(sdp);
  if (!pt) return sdp;
  const eol = sdp.includes('\r\n') ? '\r\n' : '\n';
  const lines = sdp.split(eol);
  const prefix = `a=fmtp:${pt} `;
  let found = false;
  const out = lines.map((line) => {
    if (!line.startsWith(prefix)) return line;
    found = true;
    const params = line.slice(prefix.length).split(';').map((p) => p.trim()).filter(Boolean)
      .filter((p) => !/^(stereo|sprop-stereo)=/.test(p));
    params.push('stereo=1', 'sprop-stereo=1');
    return prefix + params.join(';');
  });
  if (!found) {
    const i = out.findIndex((l) => l.toLowerCase().startsWith(`a=rtpmap:${pt} opus/`));
    out.splice(i + 1, 0, `${prefix}stereo=1;sprop-stereo=1`);
  }
  return out.join(eol);
}
