package main

import (
	"bytes"
	"errors"
	"fmt"
	"testing"
	"time"
)

func TestAudioPacketRoundTrip(t *testing.T) {
	in := AudioPacket{FrameCount: 960, Seq: 0xfffffffe, SampleTime: 1 << 40, Payload: []byte{0xfc, 1, 2, 3}}
	out, err := ParseAudioPacket(EncodeAudioPacket(in))
	if err != nil {
		t.Fatal(err)
	}
	if out.FrameCount != in.FrameCount || out.Seq != in.Seq || out.SampleTime != in.SampleTime || !bytes.Equal(out.Payload, in.Payload) {
		t.Fatalf("round trip mismatch: %+v", out)
	}
}

// Same vector as headerLayoutMatchesGoldenVector in Tests/AudioBridgeCoreTests.
func TestAudioPacketGoldenVector(t *testing.T) {
	got := EncodeAudioPacket(AudioPacket{FrameCount: 960, Seq: 0x01020304, SampleTime: 0x0102030405060708, Payload: []byte{0xaa}})
	if want := "0101c003040302010807060504030201aa"; fmt.Sprintf("%x", got) != want {
		t.Fatalf("got %x want %s", got, want)
	}
}

func TestAudioPacketRejects(t *testing.T) {
	good := EncodeAudioPacket(AudioPacket{FrameCount: 960, Payload: []byte{1}})
	cases := map[string]struct {
		buf  []byte
		want error
	}{
		"short":   {good[:10], errShortPacket},
		"version": {append([]byte{9}, good[1:]...), errVersion},
		"type":    {append([]byte{1, 7}, good[2:]...), errType},
		"frames":  {EncodeAudioPacket(AudioPacket{FrameCount: 7, Payload: []byte{1}}), errFrames},
		"empty":   {good[:AudioHeaderSize], errPayload},
		"huge":    {EncodeAudioPacket(AudioPacket{FrameCount: 960, Payload: make([]byte, MaxOpusPacket+1)}), errPayload},
	}
	for name, c := range cases {
		if _, err := ParseAudioPacket(c.buf); !errors.Is(err, c.want) {
			t.Errorf("%s: got %v want %v", name, err, c.want)
		}
	}
}

func newTestPairing() (*Pairing, *time.Time) {
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	p := NewPairing(10 * time.Minute)
	p.Now = func() time.Time { return now }
	return p, &now
}

func TestPairingValidToken(t *testing.T) {
	p, _ := newTestPairing()
	tok, _ := p.Rotate()
	if len(tok) != 22 {
		t.Fatalf("token length %d", len(tok))
	}
	cookie, s, err := p.Redeem("10.0.0.2", tok)
	if err != nil || cookie == "" || s == nil {
		t.Fatalf("redeem: %v", err)
	}
	if got, ok := p.Lookup(cookie); !ok || got != s {
		t.Fatal("session lookup failed")
	}
	if _, ok := p.Lookup(cookie + "x"); ok {
		t.Fatal("wrong cookie accepted")
	}
}

func TestPairingInvalidExpiredRotated(t *testing.T) {
	p, now := newTestPairing()
	tok, _ := p.Rotate()
	wrong := []byte(tok)
	wrong[0] ^= 1
	if _, _, err := p.Redeem("ip", string(wrong)); !errors.Is(err, ErrInvalidToken) {
		t.Fatalf("wrong token: %v", err)
	}
	if _, _, err := p.Redeem("ip", ""); !errors.Is(err, ErrInvalidToken) {
		t.Fatalf("empty token: %v", err)
	}
	old := tok
	p.Rotate()
	if _, _, err := p.Redeem("ip", old); !errors.Is(err, ErrInvalidToken) {
		t.Fatalf("rotated token still valid: %v", err)
	}
	tok, _ = p.Rotate()
	*now = now.Add(11 * time.Minute)
	if _, _, err := p.Redeem("ip", tok); !errors.Is(err, ErrExpiredToken) {
		t.Fatalf("expired token: %v", err)
	}
	if _, _, valid := p.Current(); valid {
		t.Fatal("Current reports expired token as valid")
	}
}

func TestPairingRateLimit(t *testing.T) {
	p, now := newTestPairing()
	tok, _ := p.Rotate()
	for i := 0; i < p.PerIPLimit; i++ {
		p.Redeem("1.1.1.1", "wrong")
	}
	if _, _, err := p.Redeem("1.1.1.1", tok); !errors.Is(err, ErrRateLimited) {
		t.Fatalf("want rate limit, got %v", err)
	}
	if _, _, err := p.Redeem("2.2.2.2", tok); err != nil {
		t.Fatalf("other IP limited: %v", err)
	}
	*now = now.Add(61 * time.Second)
	if _, _, err := p.Redeem("1.1.1.1", tok); err != nil {
		t.Fatalf("window did not reset: %v", err)
	}
}

func TestPairingGlobalLimit(t *testing.T) {
	p, _ := newTestPairing()
	p.Rotate()
	p.GlobalLimit = 5
	for i := 0; i < 5; i++ {
		p.Redeem(string(rune('a'+i)), "wrong")
	}
	if _, _, err := p.Redeem("z", "wrong"); !errors.Is(err, ErrRateLimited) {
		t.Fatalf("global limit not applied: %v", err)
	}
}

func TestRevokeAll(t *testing.T) {
	p, _ := newTestPairing()
	tok, _ := p.Rotate()
	c1, _, _ := p.Redeem("a", tok)
	c2, _, _ := p.Redeem("b", tok)
	if n := p.RevokeAll(); n != 2 {
		t.Fatalf("revoked %d", n)
	}
	for _, c := range []string{c1, c2} {
		if _, ok := p.Lookup(c); ok {
			t.Fatal("revoked session still valid")
		}
	}
}

func TestKeepInterface(t *testing.T) {
	for name, want := range map[string]bool{"en0": true, "en7": true, "bridge100": true, "utun3": false, "awdl0": false, "llw0": false, "anpi0": false} {
		if keepInterface(name) != want {
			t.Errorf("%s: want %v", name, want)
		}
	}
}

func TestSessionTableIsBounded(t *testing.T) {
	p, now := newTestPairing()
	tok, _ := p.Rotate()
	p.PerIPLimit, p.GlobalLimit = 1000, 1000
	first, _, _ := p.Redeem("a", tok)
	for i := 0; i < MaxSessions; i++ {
		*now = now.Add(time.Second)
		if _, _, err := p.Redeem("a", tok); err != nil {
			t.Fatal(err)
		}
	}
	if p.SessionCount() != MaxSessions {
		t.Fatalf("sessions %d", p.SessionCount())
	}
	if _, ok := p.Lookup(first); ok {
		t.Fatal("oldest session was not evicted")
	}
}
