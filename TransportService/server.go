package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/coder/websocket"
)

const sessionCookie = "mab_session"

// Only these files are served; nothing else in the web directory is reachable.
var webFiles = map[string]string{
	"/":             "index.html",
	"/index.html":   "index.html",
	"/player.js":    "player.js",
	"/reconnect.js": "reconnect.js",
	"/sdp.js":       "sdp.js",
	"/style.css":    "style.css",
	"/latency.html": "latency.html",
	"/latency.js":   "latency.js",
	// A 4 s black video with a silent audio track. Playing it in a loop keeps an Android
	// phone's screen on where the Wake Lock API is unavailable (plain HTTP).
	"/keepawake.mp4": "keepawake.mp4",
}

// Explicit types: the platform MIME table is not guaranteed to know every extension.
var contentTypes = map[string]string{
	".html": "text/html; charset=utf-8",
	".js":   "text/javascript; charset=utf-8",
	".css":  "text/css; charset=utf-8",
	".mp4":  "video/mp4",
}

type Server struct {
	WebDir  string
	Pairing *Pairing
	Hub     *Hub
	OnPair  func(s *Session)
	ctx     context.Context
}

func NewServer(ctx context.Context, webDir string, p *Pairing, h *Hub) *Server {
	return &Server{WebDir: webDir, Pairing: p, Hub: h, ctx: ctx}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/pair", s.handlePair)
	mux.HandleFunc("GET /api/session", s.handleSession)
	mux.HandleFunc("GET /ws", s.handleWS)
	mux.HandleFunc("GET /", s.handleStatic)
	return securityHeaders(mux)
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Security-Policy", "default-src 'self'; connect-src 'self'; media-src 'self' blob:; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Cache-Control", "no-store")
		h.Set("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
		next.ServeHTTP(w, r)
	})
}

func (s *Server) handleStatic(w http.ResponseWriter, r *http.Request) {
	name, ok := webFiles[r.URL.Path]
	if !ok {
		http.NotFound(w, r)
		return
	}
	f, err := os.Open(filepath.Join(s.WebDir, name))
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		http.NotFound(w, r)
		return
	}
	if ct, ok := contentTypes[filepath.Ext(name)]; ok {
		w.Header().Set("Content-Type", ct)
	}
	http.ServeContent(w, r, name, st.ModTime(), f)
}

// sameOrigin requires the Origin header (browsers always send it on POST and WebSocket)
// to name exactly this host.
func sameOrigin(r *http.Request) bool {
	o := r.Header.Get("Origin")
	if o == "" {
		return false
	}
	u, err := url.Parse(o)
	if err != nil {
		return false
	}
	return (u.Scheme == "http" || u.Scheme == "https") && strings.EqualFold(u.Host, r.Host)
}

func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func (s *Server) handlePair(w http.ResponseWriter, r *http.Request) {
	if !sameOrigin(r) {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "origin"})
		return
	}
	var body struct {
		Token string `json:"token"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 1024)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad_request"})
		return
	}
	cookie, sess, err := s.Pairing.Redeem(clientIP(r), body.Token)
	switch {
	case errors.Is(err, ErrRateLimited):
		writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "rate_limited"})
		return
	case errors.Is(err, ErrExpiredToken):
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "expired"})
		return
	case err != nil:
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid"})
		return
	}
	http.SetCookie(w, &http.Cookie{
		Name: sessionCookie, Value: cookie, Path: "/", HttpOnly: true, SameSite: http.SameSiteStrictMode,
		Secure: r.TLS != nil,
	})
	if s.OnPair != nil {
		s.OnPair(sess)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "session": sess.ID})
}

func (s *Server) session(r *http.Request) (*Session, bool) {
	c, err := r.Cookie(sessionCookie)
	if err != nil {
		return nil, false
	}
	return s.Pairing.Lookup(c.Value)
}

func (s *Server) handleSession(w http.ResponseWriter, r *http.Request) {
	sess, ok := s.session(r)
	if !ok {
		writeJSON(w, http.StatusOK, map[string]any{"paired": false})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"paired": true, "session": sess.ID})
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	sess, ok := s.session(r)
	if !ok {
		http.Error(w, "not paired", http.StatusUnauthorized)
		return
	}
	if !sameOrigin(r) {
		http.Error(w, "origin", http.StatusForbidden)
		return
	}
	ws, err := websocket.Accept(w, r, nil) // also verifies Origin == Host
	if err != nil {
		return
	}
	s.Hub.Serve(s.ctx, ws, sess, clientIP(r))
}

// NewHTTPServer has no ReadTimeout on purpose: it would also cut long-lived WebSockets.
func NewHTTPServer(h http.Handler) *http.Server {
	return &http.Server{
		Handler:           h,
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    8 << 10,
	}
}
