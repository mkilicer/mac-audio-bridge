package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/pion/ice/v4"
	"github.com/pion/interceptor"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

// OpusFmtp asks for stereo in both directions; the player also sets stereo=1 in its answer.
const OpusFmtp = "minptime=10;useinbandfec=1;stereo=1;sprop-stereo=1"

// SignalMessage is the JSON exchanged over the signaling WebSocket.
type SignalMessage struct {
	Type    string          `json:"type"`
	SDP     string          `json:"sdp,omitempty"`
	Code    string          `json:"code,omitempty"`
	Message string          `json:"message,omitempty"`
	Stats   json.RawMessage `json:"stats,omitempty"`
}

// ClientStats is what the browser reports about its own receive side (labelled as such in the UI).
type ClientStats struct {
	JitterBufferMs  float64 `json:"jitterBufferMs"`
	RTTMs           float64 `json:"rttMs"`
	PacketsLost     int64   `json:"packetsLost"`
	PacketsReceived int64   `json:"packetsReceived"`
	ConcealedPct    float64 `json:"concealedPct"`
	AudioLevel      float64 `json:"audioLevel"`
	Volume          float64 `json:"volume"`
}

type Peer struct {
	ID        string
	SessionID string
	Remote    string
	Since     time.Time
	pc        *webrtc.PeerConnection
	cancel    context.CancelFunc
	state     atomic.Value // string
	stats     atomic.Value // ClientStats
}

type PeerStatus struct {
	ID      string       `json:"id"`
	Session string       `json:"session"`
	Remote  string       `json:"remote"`
	State   string       `json:"state"`
	Seconds int64        `json:"seconds"`
	Stats   *ClientStats `json:"stats,omitempty"`
}

type Hub struct {
	api   *webrtc.API
	track *webrtc.TrackLocalStaticSample

	mu         sync.Mutex
	peers      map[string]*Peer
	maxClients int

	PacketsIn    atomic.Uint64
	PacketsBad   atomic.Uint64
	SeqGaps      atomic.Uint64
	lastSeq      atomic.Uint32
	haveSeq      atomic.Bool
	lastPacket   atomic.Int64 // unix nanos
	OfferTimeout time.Duration
	OnChange     func()
}

type HubOptions struct {
	UDPMux        ice.UDPMux
	Loopback      bool
	MaxClients    int
	InterfaceKeep func(name string) bool
}

func NewHub(o HubOptions) (*Hub, error) {
	m := &webrtc.MediaEngine{}
	if err := m.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2, SDPFmtpLine: OpusFmtp,
		},
		PayloadType: 111,
	}, webrtc.RTPCodecTypeAudio); err != nil {
		return nil, err
	}
	reg := &interceptor.Registry{}
	if err := webrtc.RegisterDefaultInterceptors(m, reg); err != nil {
		return nil, err
	}
	se := webrtc.SettingEngine{}
	se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	// The phone's candidates are usually mDNS (.local) names. We do not resolve them (no multicast
	// traffic from the Mac); the phone's connectivity checks reach our host candidate and ICE
	// learns the phone's address as a peer-reflexive candidate.
	se.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	se.SetICETimeouts(4*time.Second, 10*time.Second, time.Second)
	se.SetIncludeLoopbackCandidate(o.Loopback)
	if o.UDPMux != nil {
		se.SetICEUDPMux(o.UDPMux)
	}
	if o.InterfaceKeep != nil {
		se.SetInterfaceFilter(o.InterfaceKeep)
	}
	api := webrtc.NewAPI(webrtc.WithMediaEngine(m), webrtc.WithInterceptorRegistry(reg), webrtc.WithSettingEngine(se))
	track, err := webrtc.NewTrackLocalStaticSample(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2, SDPFmtpLine: OpusFmtp},
		"audio", "macaudiobridge")
	if err != nil {
		return nil, err
	}
	max := o.MaxClients
	if max < 1 {
		max = 1
	}
	return &Hub{api: api, track: track, peers: map[string]*Peer{}, maxClients: max, OfferTimeout: 3 * time.Second}, nil
}

func (h *Hub) SetMaxClients(n int) {
	if n < 1 {
		n = 1
	}
	if n > 8 {
		n = 8
	}
	h.mu.Lock()
	h.maxClients = n
	h.mu.Unlock()
}

// WriteOpus forwards one Opus packet to every connected peer. RTP timestamps advance by the
// packet's frame count, so the receiver sees the Mac's capture clock.
func (h *Hub) WriteOpus(p AudioPacket) error {
	h.PacketsIn.Add(1)
	h.lastPacket.Store(time.Now().UnixNano())
	if h.haveSeq.Load() {
		if d := p.Seq - h.lastSeq.Load(); d != 1 {
			h.SeqGaps.Add(1)
		}
	}
	h.lastSeq.Store(p.Seq)
	h.haveSeq.Store(true)
	return h.track.WriteSample(media.Sample{
		Data:     p.Payload,
		Duration: time.Duration(p.FrameCount) * time.Second / 48000,
	})
}

func (h *Hub) LastPacketAge() time.Duration {
	n := h.lastPacket.Load()
	if n == 0 {
		return -1
	}
	return time.Since(time.Unix(0, n))
}

func (h *Hub) Status() []PeerStatus {
	h.mu.Lock()
	defer h.mu.Unlock()
	out := make([]PeerStatus, 0, len(h.peers))
	for _, p := range h.peers {
		st := PeerStatus{ID: p.ID, Session: p.SessionID, Remote: p.Remote, Seconds: int64(time.Since(p.Since).Seconds())}
		st.State, _ = p.state.Load().(string)
		if cs, ok := p.stats.Load().(ClientStats); ok {
			st.Stats = &cs
		}
		out = append(out, st)
	}
	return out
}

// DisconnectAll drops every peer (used on revoke and shutdown).
func (h *Hub) DisconnectAll() {
	h.mu.Lock()
	peers := make([]*Peer, 0, len(h.peers))
	for _, p := range h.peers {
		peers = append(peers, p)
	}
	h.mu.Unlock()
	for _, p := range peers {
		p.cancel()
	}
}

func (h *Hub) changed() {
	if h.OnChange != nil {
		h.OnChange()
	}
}

var errBusy = errors.New("busy")

// admit registers a new peer. A reconnect from the same session replaces that session's old peer.
func (h *Hub) admit(p *Peer) (replaced *Peer, err error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, old := range h.peers {
		if old.SessionID == p.SessionID {
			replaced = old
			delete(h.peers, old.ID)
			break
		}
	}
	if len(h.peers) >= h.maxClients {
		if replaced != nil {
			h.peers[replaced.ID] = replaced
		}
		return nil, errBusy
	}
	h.peers[p.ID] = p
	return replaced, nil
}

func (h *Hub) remove(p *Peer) {
	h.mu.Lock()
	if cur, ok := h.peers[p.ID]; ok && cur == p {
		delete(h.peers, p.ID)
	}
	h.mu.Unlock()
	h.changed()
}

// Serve runs signaling and the peer connection for one WebSocket until either side goes away.
func (h *Hub) Serve(parent context.Context, ws *websocket.Conn, sess *Session, remote string) {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	ws.SetReadLimit(16 << 10)

	peer := &Peer{ID: randomString(6), SessionID: sess.ID, Remote: remote, Since: time.Now(), cancel: cancel}
	peer.state.Store("signaling")
	replaced, err := h.admit(peer)
	if err != nil {
		_ = wsjson.Write(ctx, ws, SignalMessage{Type: "error", Code: "busy",
			Message: "Başka bir cihaz zaten bağlı."})
		ws.Close(websocket.StatusTryAgainLater, "busy")
		return
	}
	if replaced != nil {
		replaced.cancel()
	}
	defer h.remove(peer)
	h.changed()

	pc, err := h.api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		h.fail(ctx, ws, "pc", err)
		return
	}
	peer.pc = pc
	defer pc.Close()

	sender, err := pc.AddTrack(h.track)
	if err != nil {
		h.fail(ctx, ws, "track", err)
		return
	}
	go func() { // RTCP must be drained for the interceptors (NACK, reports) to work.
		buf := make([]byte, 1500)
		for {
			if _, _, err := sender.Read(buf); err != nil {
				return
			}
		}
	}()
	pc.OnConnectionStateChange(func(s webrtc.PeerConnectionState) {
		peer.state.Store(s.String())
		h.changed()
		if s == webrtc.PeerConnectionStateFailed || s == webrtc.PeerConnectionStateClosed {
			cancel()
		}
	})

	offer, err := pc.CreateOffer(nil)
	if err != nil {
		h.fail(ctx, ws, "offer", err)
		return
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(offer); err != nil {
		h.fail(ctx, ws, "local", err)
		return
	}
	select {
	case <-gathered:
	case <-time.After(h.OfferTimeout):
	case <-ctx.Done():
		return
	}
	if err := wsjson.Write(ctx, ws, SignalMessage{Type: "offer", SDP: pc.LocalDescription().SDP}); err != nil {
		return
	}

	go h.keepalive(ctx, ws, cancel)
	for {
		var msg SignalMessage
		if err := wsjson.Read(ctx, ws, &msg); err != nil {
			return
		}
		switch msg.Type {
		case "answer":
			if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: msg.SDP}); err != nil {
				h.fail(ctx, ws, "answer", err)
				return
			}
		case "stats":
			var cs ClientStats
			if json.Unmarshal(msg.Stats, &cs) == nil {
				peer.stats.Store(cs)
			}
		case "bye":
			ws.Close(websocket.StatusNormalClosure, "bye")
			return
		}
	}
}

func (h *Hub) keepalive(ctx context.Context, ws *websocket.Conn, cancel context.CancelFunc) {
	t := time.NewTicker(10 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			ws.Close(websocket.StatusGoingAway, "closing")
			return
		case <-t.C:
			pctx, c := context.WithTimeout(ctx, 5*time.Second)
			err := ws.Ping(pctx)
			c()
			if err != nil {
				cancel()
				return
			}
		}
	}
}

func (h *Hub) fail(ctx context.Context, ws *websocket.Conn, where string, err error) {
	logf("peer %s: %v", where, err)
	_ = wsjson.Write(ctx, ws, SignalMessage{Type: "error", Code: "internal", Message: fmt.Sprintf("%s hatası", where)})
	ws.Close(websocket.StatusInternalError, where)
}
