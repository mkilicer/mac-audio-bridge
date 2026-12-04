package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"sync"
	"time"
)

var (
	ErrRateLimited  = errors.New("too many pairing attempts")
	ErrInvalidToken = errors.New("invalid pairing token")
	ErrExpiredToken = errors.New("pairing token expired")
)

// Session is a paired browser. It lives until the server stops or sessions are revoked.
type Session struct {
	ID       string // short random id, safe to show in the UI
	PairedAt time.Time
	RemoteIP string
}

type window struct {
	start time.Time
	count int
}

// Pairing owns the current pairing token, the paired sessions and the pairing rate limits.
// Tokens and cookies are never logged.
type Pairing struct {
	mu       sync.Mutex
	token    string
	expires  time.Time
	ttl      time.Duration
	sessions map[[32]byte]*Session
	perIP    map[string]*window
	global   window

	PerIPLimit  int
	GlobalLimit int
	Window      time.Duration
	Now         func() time.Time
}

func NewPairing(ttl time.Duration) *Pairing {
	return &Pairing{
		ttl:         ttl,
		sessions:    map[[32]byte]*Session{},
		perIP:       map[string]*window{},
		PerIPLimit:  10,
		GlobalLimit: 60,
		Window:      time.Minute,
		Now:         time.Now,
	}
}

func randomString(nBytes int) string {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err != nil {
		panic("crypto/rand failed: " + err.Error())
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

// MaxSessions bounds how many paired browsers are remembered at once.
const MaxSessions = 16

// Rotate replaces the pairing token. The old token stops working immediately.
func (p *Pairing) Rotate() (string, time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.token = randomString(16)
	p.expires = p.Now().Add(p.ttl)
	return p.token, p.expires
}

// Current returns the token and whether it is still valid.
func (p *Pairing) Current() (string, time.Time, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.token, p.expires, p.token != "" && p.Now().Before(p.expires)
}

func (p *Pairing) allow(ip string) bool {
	now := p.Now()
	if now.Sub(p.global.start) >= p.Window {
		p.global = window{start: now}
	}
	w := p.perIP[ip]
	if w == nil || now.Sub(w.start) >= p.Window {
		w = &window{start: now}
		p.perIP[ip] = w
	}
	if len(p.perIP) > 1024 { // bound memory: drop stale windows
		for k, v := range p.perIP {
			if now.Sub(v.start) >= p.Window {
				delete(p.perIP, k)
			}
		}
	}
	if w.count >= p.PerIPLimit || p.global.count >= p.GlobalLimit {
		return false
	}
	w.count++
	p.global.count++
	return true
}

// Redeem checks a pairing token and, if valid, creates a session and returns its cookie value.
func (p *Pairing) Redeem(ip, token string) (cookie string, s *Session, err error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.allow(ip) {
		return "", nil, ErrRateLimited
	}
	if p.token == "" || len(token) != len(p.token) ||
		subtle.ConstantTimeCompare([]byte(token), []byte(p.token)) != 1 {
		return "", nil, ErrInvalidToken
	}
	if !p.Now().Before(p.expires) {
		return "", nil, ErrExpiredToken
	}
	// Bounded: the oldest session is forgotten when the table is full.
	if len(p.sessions) >= MaxSessions {
		var oldestKey [32]byte
		var oldest *Session
		for k, v := range p.sessions {
			if oldest == nil || v.PairedAt.Before(oldest.PairedAt) {
				oldestKey, oldest = k, v
			}
		}
		delete(p.sessions, oldestKey)
	}
	cookie = randomString(32)
	s = &Session{ID: randomString(6), PairedAt: p.Now(), RemoteIP: ip}
	p.sessions[sha256.Sum256([]byte(cookie))] = s
	return cookie, s, nil
}

func (p *Pairing) Lookup(cookie string) (*Session, bool) {
	if cookie == "" || len(cookie) > 128 {
		return nil, false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	s, ok := p.sessions[sha256.Sum256([]byte(cookie))]
	return s, ok
}

// RevokeAll forgets every session; their cookies stop working.
func (p *Pairing) RevokeAll() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	n := len(p.sessions)
	p.sessions = map[[32]byte]*Session{}
	return n
}

func (p *Pairing) SessionCount() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.sessions)
}
