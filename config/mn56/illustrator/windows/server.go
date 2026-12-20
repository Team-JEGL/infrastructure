package main

import (
	"context"
	"crypto/sha256"
	"fmt"
	"net"
	"net/http"
	"time"
)

const host = "localhost:8765"
const origin = "http://" + host
const digest = "85c18d290fc2fbcdddc41f5400aff1a68c0b4da1e50ced5dc575acef50c225e1"

func start(page string, config net.ListenConfig) (*http.Server, error) {
	if fmt.Sprintf("%x", sha256.Sum256([]byte(page))) != digest {
		return nil, fmt.Errorf("승인 페이지 무결성 오류")
	}
	v4, err := config.Listen(context.Background(), "tcp4", "127.0.0.1:8765")
	if err != nil {
		return nil, err
	}
	v6, err := config.Listen(context.Background(), "tcp6", "[::1]:8765")
	if err != nil {
		v4.Close()
		return nil, err
	}
	server := &http.Server{ReadTimeout: 5 * time.Second, WriteTimeout: 5 * time.Second, MaxHeaderBytes: 8192,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Content-Security-Policy", "frame-ancestors 'none'")
			w.Header().Set("X-Content-Type-Options", "nosniff")
			if r.Host != host || r.RequestURI != "/" || r.Method != "GET" || r.ContentLength != 0 {
				w.WriteHeader(404)
				return
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprint(w, page)
		})}
	server.SetKeepAlivesEnabled(false)
	for _, l := range []net.Listener{v4, v6} {
		go func() {
			if err := server.Serve(l); err != http.ErrServerClosed {
				panic("loopback listener stopped")
			}
		}()
	}
	return server, nil
}
