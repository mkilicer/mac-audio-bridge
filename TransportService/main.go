// mab-transport is the network side of MacAudioBridge: a local web server, pairing,
// WebSocket signaling and a WebRTC (Pion) sender. The Mac app starts it as a child process,
// sends Opus packets over a unixgram socket and control commands as JSON lines on stdin,
// and reads events as JSON lines on stdout. When stdin closes (the app quit or crashed),
// it shuts down.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/pion/ice/v4"
)

var version = "dev"

var (
	outMu sync.Mutex
	out   = bufio.NewWriter(os.Stdout)
)

// emit writes one event as a JSON line to stdout.
func emit(event string, fields map[string]any) {
	if fields == nil {
		fields = map[string]any{}
	}
	fields["event"] = event
	b, err := json.Marshal(fields)
	if err != nil {
		return
	}
	outMu.Lock()
	out.Write(b)
	out.WriteByte('\n')
	out.Flush()
	outMu.Unlock()
}

func logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "mab-transport: "+format+"\n", args...)
}

// keepInterface skips VPN tunnels, AirDrop and other virtual links: the phone is on the LAN.
func keepInterface(name string) bool {
	for _, p := range []string{"utun", "awdl", "llw", "anpi", "ap", "gif", "stf", "ipsec", "ppp"} {
		if strings.HasPrefix(name, p) {
			return false
		}
	}
	return true
}

func keepIP(ip net.IP) bool {
	ip4 := ip.To4()
	if ip4 == nil {
		return false
	}
	return !ip4.IsLinkLocalUnicast()
}

type listeners struct {
	port int
	tcp  net.Listener
	mux  *ice.MultiUDPMuxDefault
}

// listen opens TCP (HTTP) and UDP (WebRTC) on the same port number, trying the next ports
// when one is taken.
func listen(bind string, first, tries int, loopback bool) (*listeners, error) {
	var lastErr error
	for port := first; port < first+tries; port++ {
		tl, err := net.Listen("tcp4", net.JoinHostPort(bind, fmt.Sprint(port)))
		if err != nil {
			lastErr = err
			continue
		}
		opts := []ice.UDPMuxFromPortOption{
			ice.UDPMuxFromPortWithInterfaceFilter(keepInterface),
			ice.UDPMuxFromPortWithIPFilter(keepIP),
			ice.UDPMuxFromPortWithNetworks(ice.NetworkTypeUDP4),
		}
		if loopback {
			opts = append(opts, ice.UDPMuxFromPortWithLoopback())
		}
		mux, err := ice.NewMultiUDPMuxFromPort(port, opts...)
		if err != nil {
			tl.Close()
			lastErr = err
			continue
		}
		return &listeners{port: port, tcp: tl, mux: mux}, nil
	}
	return nil, fmt.Errorf("no free port in %d-%d: %w", first, first+tries-1, lastErr)
}

func localIPv4s() []string {
	var ips []string
	ifaces, _ := net.Interfaces()
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 || !keepInterface(ifc.Name) {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && keepIP(n.IP) {
				ips = append(ips, ifc.Name+"="+n.IP.String())
			}
		}
	}
	return ips
}

type controlMsg struct {
	Cmd   string `json:"cmd"`
	Value int    `json:"value"`
}

func main() {
	port := flag.Int("port", 8765, "first TCP/UDP port to try")
	tries := flag.Int("port-tries", 10, "how many consecutive ports to try")
	bind := flag.String("bind", "", "IPv4 address for HTTP (empty = all interfaces)")
	webDir := flag.String("web", "", "directory with the web player files")
	sock := flag.String("socket", "", "unixgram socket path to receive Opus packets on")
	maxClients := flag.Int("max-clients", 1, "simultaneous receivers")
	ttl := flag.Duration("token-ttl", 10*time.Minute, "pairing token lifetime")
	loopback := flag.Bool("loopback", false, "offer loopback ICE candidates (tests on this Mac)")
	showVersion := flag.Bool("version", false, "print version and exit")
	flag.Parse()
	if *showVersion {
		fmt.Println(version)
		return
	}
	if *webDir == "" || *sock == "" {
		logf("-web and -socket are required")
		os.Exit(2)
	}
	if err := run(*port, *tries, *bind, *webDir, *sock, *maxClients, *ttl, *loopback); err != nil {
		emit("fatal", map[string]any{"error": err.Error()})
		logf("%v", err)
		os.Exit(1)
	}
}

func run(port, tries int, bind, webDir, sock string, maxClients int, ttl time.Duration, loopback bool) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGINT, syscall.SIGTERM)
	go func() { <-sigs; cancel() }()

	ls, err := listen(bind, port, tries, loopback)
	if err != nil {
		emit("portError", map[string]any{"first": port, "tries": tries, "error": err.Error()})
		return err
	}
	defer ls.mux.Close()

	hub, err := NewHub(HubOptions{UDPMux: ls.mux, Loopback: loopback, MaxClients: maxClients, InterfaceKeep: keepInterface})
	if err != nil {
		return err
	}
	pairing := NewPairing(ttl)

	// The socket path comes from the app (a fresh private directory); only a socket we
	// created ourselves is ever removed.
	if fi, err := os.Lstat(sock); err == nil && fi.Mode()&os.ModeSocket != 0 {
		_ = os.Remove(sock)
	}
	audio, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: sock, Net: "unixgram"})
	if err != nil {
		return fmt.Errorf("audio socket: %w", err)
	}
	_ = os.Chmod(sock, 0o600)
	_ = audio.SetReadBuffer(256 << 10)
	defer func() {
		audio.Close()
		if fi, err := os.Lstat(sock); err == nil && fi.Mode()&os.ModeSocket != 0 {
			_ = os.Remove(sock)
		}
	}()

	srv := NewServer(ctx, webDir, pairing, hub)
	srv.OnPair = func(s *Session) { emit("paired", map[string]any{"session": s.ID, "remote": s.RemoteIP}) }
	var statusMu sync.Mutex
	sendStatus := func() {
		statusMu.Lock()
		defer statusMu.Unlock()
		age := hub.LastPacketAge()
		emit("status", map[string]any{
			"peers":           hub.Status(),
			"sessions":        pairing.SessionCount(),
			"packetsIn":       hub.PacketsIn.Load(),
			"packetsBad":      hub.PacketsBad.Load(),
			"seqGaps":         hub.SeqGaps.Load(),
			"lastPacketAgoMs": age.Milliseconds(),
		})
	}
	hub.OnChange = func() { go sendStatus() }

	httpSrv := NewHTTPServer(srv.Handler())
	httpErr := make(chan error, 1)
	go func() { httpErr <- httpSrv.Serve(ls.tcp) }()

	addrs := localIPv4s()
	emit("listening", map[string]any{"port": ls.port, "addresses": addrs, "version": version})
	tok, exp := pairing.Rotate()
	emit("pairing", map[string]any{"token": tok, "expiresAt": exp.UTC().Format(time.RFC3339)})

	// Audio packets.
	go func() {
		buf := make([]byte, MaxDatagram+64)
		for {
			n, _, err := audio.ReadFromUnix(buf)
			if err != nil {
				if !errors.Is(err, net.ErrClosed) {
					logf("audio socket: %v", err)
				}
				cancel()
				return
			}
			p, err := ParseAudioPacket(buf[:n])
			if err != nil {
				hub.PacketsBad.Add(1)
				continue
			}
			if err := hub.WriteOpus(p); err != nil && !errors.Is(err, net.ErrClosed) {
				hub.PacketsBad.Add(1)
			}
		}
	}()

	// Control commands on stdin. EOF means the app is gone: shut down.
	go func() {
		sc := bufio.NewScanner(os.Stdin)
		sc.Buffer(make([]byte, 4096), 64<<10)
		for sc.Scan() {
			var m controlMsg
			if json.Unmarshal(sc.Bytes(), &m) != nil {
				continue
			}
			switch m.Cmd {
			case "rotate":
				t, e := pairing.Rotate()
				emit("pairing", map[string]any{"token": t, "expiresAt": e.UTC().Format(time.RFC3339)})
			case "revoke":
				n := pairing.RevokeAll()
				hub.DisconnectAll()
				t, e := pairing.Rotate()
				emit("revoked", map[string]any{"sessions": n})
				emit("pairing", map[string]any{"token": t, "expiresAt": e.UTC().Format(time.RFC3339)})
			case "maxClients":
				hub.SetMaxClients(m.Value)
			case "status":
				sendStatus()
			case "shutdown":
				cancel()
				return
			}
		}
		cancel()
	}()

	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			hub.DisconnectAll()
			sctx, c := context.WithTimeout(context.Background(), 2*time.Second)
			_ = httpSrv.Shutdown(sctx)
			c()
			emit("stopped", nil)
			return nil
		case err := <-httpErr:
			if !errors.Is(err, http.ErrServerClosed) {
				return fmt.Errorf("http: %w", err)
			}
		case <-ticker.C:
			if now := localIPv4s(); !slices.Equal(now, addrs) {
				addrs = now
				emit("addresses", map[string]any{"addresses": now})
			}
			if _, _, valid := pairing.Current(); !valid {
				t, e := pairing.Rotate()
				emit("pairing", map[string]any{"token": t, "expiresAt": e.UTC().Format(time.RFC3339)})
			}
			sendStatus()
		}
	}
}
