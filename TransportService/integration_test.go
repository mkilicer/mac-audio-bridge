package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/pion/webrtc/v4"
)

type testEnv struct {
	base    string
	pairing *Pairing
	hub     *Hub
	cancel  context.CancelFunc
}

func startTestServer(t *testing.T, maxClients int) *testEnv {
	t.Helper()
	web := t.TempDir()
	for _, f := range []string{"index.html", "player.js", "style.css", "keepawake.mp4"} {
		os.WriteFile(filepath.Join(web, f), []byte("<!-- "+f+" -->"), 0o644)
	}
	os.WriteFile(filepath.Join(web, "secret.txt"), []byte("nope"), 0o644)
	ls, err := listen("127.0.0.1", 18765, 50, true)
	if err != nil {
		t.Fatal(err)
	}
	hub, err := NewHub(HubOptions{UDPMux: ls.mux, Loopback: true, MaxClients: maxClients})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	p := NewPairing(time.Minute)
	srv := NewHTTPServer(NewServer(ctx, web, p, hub).Handler())
	go srv.Serve(ls.tcp)
	t.Cleanup(func() {
		cancel()
		hub.DisconnectAll()
		srv.Close()
		ls.mux.Close()
	})
	return &testEnv{base: fmt.Sprintf("http://127.0.0.1:%d", ls.port), pairing: p, hub: hub, cancel: cancel}
}

func (e *testEnv) client(t *testing.T) *http.Client {
	jar, _ := cookiejar.New(nil)
	return &http.Client{Jar: jar, Timeout: 5 * time.Second}
}

func (e *testEnv) pair(t *testing.T, c *http.Client, token, origin string) int {
	req, _ := http.NewRequest("POST", e.base+"/api/pair", strings.NewReader(`{"token":"`+token+`"}`))
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	resp, err := c.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func TestHTTPStaticAllowlistAndHeaders(t *testing.T) {
	e := startTestServer(t, 1)
	c := e.client(t)
	for path, want := range map[string]int{"/": 200, "/player.js": 200, "/keepawake.mp4": 200, "/secret.txt": 404, "/../secret.txt": 404, "/reconnect.js": 404, "/sdp.js": 404} {
		resp, err := c.Get(e.base + path)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != want {
			t.Errorf("%s: got %d want %d", path, resp.StatusCode, want)
		}
		if path == "/keepawake.mp4" && resp.Header.Get("Content-Type") != "video/mp4" {
			t.Errorf("keepawake.mp4 content type %q", resp.Header.Get("Content-Type"))
		}
		if path == "/" && !strings.Contains(resp.Header.Get("Content-Security-Policy"), "default-src 'self'") {
			t.Error("missing CSP")
		}
	}
}

func TestPairEndpoint(t *testing.T) {
	e := startTestServer(t, 1)
	tok, _ := e.pairing.Rotate()
	c := e.client(t)
	if code := e.pair(t, c, tok, ""); code != http.StatusForbidden {
		t.Errorf("missing Origin: %d", code)
	}
	if code := e.pair(t, c, tok, "http://evil.example"); code != http.StatusForbidden {
		t.Errorf("foreign Origin: %d", code)
	}
	if code := e.pair(t, c, "wrong", e.base); code != http.StatusUnauthorized {
		t.Errorf("wrong token: %d", code)
	}
	if code := e.pair(t, c, tok, e.base); code != http.StatusOK {
		t.Fatalf("good token: %d", code)
	}
	u, _ := url.Parse(e.base)
	cookies := c.Jar.Cookies(u)
	if len(cookies) != 1 || cookies[0].Name != sessionCookie {
		t.Fatalf("cookie not set: %v", cookies)
	}
	resp, _ := c.Get(e.base + "/api/session")
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !bytes.Contains(body, []byte(`"paired":true`)) {
		t.Fatalf("session: %s", body)
	}
}

func dialWS(t *testing.T, e *testEnv, c *http.Client, origin string) (*websocket.Conn, *http.Response, error) {
	h := http.Header{}
	h.Set("Origin", origin)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return websocket.Dial(ctx, strings.Replace(e.base, "http", "ws", 1)+"/ws", &websocket.DialOptions{HTTPClient: c, HTTPHeader: h})
}

func TestWebSocketRequiresSessionAndOrigin(t *testing.T) {
	e := startTestServer(t, 1)
	c := e.client(t)
	if _, resp, err := dialWS(t, e, c, e.base); err == nil || resp == nil || resp.StatusCode != 401 {
		t.Fatalf("unpaired ws allowed: %v", err)
	}
	tok, _ := e.pairing.Rotate()
	e.pair(t, c, tok, e.base)
	if _, resp, err := dialWS(t, e, c, "http://evil.example"); err == nil || resp == nil || resp.StatusCode != 403 {
		t.Fatalf("foreign origin ws allowed: %v", err)
	}
}

// receiver is a Pion peer standing in for the phone's browser.
type receiver struct {
	pc      *webrtc.PeerConnection
	ws      *websocket.Conn
	packets chan []byte
	errMsg  chan SignalMessage
}

func connectReceiver(t *testing.T, e *testEnv, c *http.Client) *receiver {
	t.Helper()
	ws, _, err := dialWS(t, e, c, e.base)
	if err != nil {
		t.Fatal(err)
	}
	r := &receiver{ws: ws, packets: make(chan []byte, 512), errMsg: make(chan SignalMessage, 1)}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var offer SignalMessage
	if err := wsjson.Read(ctx, ws, &offer); err != nil {
		t.Fatal(err)
	}
	if offer.Type == "error" {
		r.errMsg <- offer
		return r
	}
	if offer.Type != "offer" || !strings.Contains(offer.SDP, "opus/48000/2") || !strings.Contains(offer.SDP, "stereo=1") {
		t.Fatalf("bad offer: %+v", offer.Type)
	}
	se := webrtc.SettingEngine{}
	se.SetIncludeLoopbackCandidate(true)
	se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	m := &webrtc.MediaEngine{}
	m.RegisterDefaultCodecs()
	api := webrtc.NewAPI(webrtc.WithSettingEngine(se), webrtc.WithMediaEngine(m))
	pc, err := api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	r.pc = pc
	pc.OnTrack(func(tr *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			pkt, _, err := tr.ReadRTP()
			if err != nil {
				return
			}
			select {
			case r.packets <- pkt.Payload:
			default:
			}
		}
	})
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offer.SDP}); err != nil {
		t.Fatal(err)
	}
	ans, _ := pc.CreateAnswer(nil)
	g := webrtc.GatheringCompletePromise(pc)
	pc.SetLocalDescription(ans)
	<-g
	if err := wsjson.Write(ctx, ws, SignalMessage{Type: "answer", SDP: pc.LocalDescription().SDP}); err != nil {
		t.Fatal(err)
	}
	return r
}

func (r *receiver) close() {
	if r.pc != nil {
		r.pc.Close()
	}
	r.ws.Close(websocket.StatusNormalClosure, "")
}

func pumpAudio(ctx context.Context, h *Hub) {
	seq := uint32(0)
	t := time.NewTicker(20 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			// Not real Opus: the receiver here only checks that payloads arrive intact.
			payload := []byte(fmt.Sprintf("pkt-%06d", seq))
			h.WriteOpus(AudioPacket{FrameCount: 960, Seq: seq, SampleTime: uint64(seq) * 960, Payload: payload})
			seq++
		}
	}
}

func waitPackets(t *testing.T, r *receiver, n int) {
	t.Helper()
	deadline := time.After(10 * time.Second)
	got := 0
	for got < n {
		select {
		case p := <-r.packets:
			if !bytes.HasPrefix(p, []byte("pkt-")) {
				t.Fatalf("payload corrupted: %q", p)
			}
			got++
		case <-deadline:
			t.Fatalf("received %d/%d packets", got, n)
		}
	}
}

func TestEndToEndPionReceiver(t *testing.T) {
	e := startTestServer(t, 1)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go pumpAudio(ctx, e.hub)

	tok, _ := e.pairing.Rotate()
	phone := e.client(t)
	e.pair(t, phone, tok, e.base)
	r := connectReceiver(t, e, phone)
	defer r.close()
	waitPackets(t, r, 25)

	// A second paired device is refused while the limit is 1.
	other := e.client(t)
	e.pair(t, other, tok, e.base)
	r2 := connectReceiver(t, e, other)
	select {
	case m := <-r2.errMsg:
		if m.Code != "busy" {
			t.Fatalf("want busy, got %+v", m)
		}
	default:
		t.Fatal("second device was not refused")
	}
	r2.close()

	// The same device reconnecting replaces its old connection and gets live audio again.
	r.close()
	r3 := connectReceiver(t, e, phone)
	defer r3.close()
	waitPackets(t, r3, 10)

	st, _ := json.Marshal(e.hub.Status())
	if n := len(e.hub.Status()); n != 1 {
		t.Fatalf("want 1 peer after reconnect, got %d: %s", n, st)
	}

	// Revoking sessions drops the peer and the cookie stops working.
	e.pairing.RevokeAll()
	e.hub.DisconnectAll()
	time.Sleep(300 * time.Millisecond)
	if _, resp, err := dialWS(t, e, phone, e.base); err == nil || resp.StatusCode != 401 {
		t.Fatal("revoked session could reconnect")
	}
}

func TestPortFallback(t *testing.T) {
	busy, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	port := busy.Addr().(*net.TCPAddr).Port
	ls, err := listen("127.0.0.1", port, 5, true)
	if err != nil {
		t.Fatal(err)
	}
	defer ls.tcp.Close()
	defer ls.mux.Close()
	if ls.port == port {
		t.Fatal("did not skip the busy port")
	}
}
