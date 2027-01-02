package main

import (
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"testing"
)

func TestLauncher(t *testing.T) {
	data, err := os.ReadFile("../approve.html")
	if err != nil {
		t.Fatal(err)
	}
	page := string(data)
	config := net.ListenConfig{}
	if s, err := start(page+"!", config); err == nil {
		s.Close()
		t.Fatal("modified page")
	}
	for _, addr := range []string{"127.0.0.1:8765", "[::1]:8765"} {
		l, err := net.Listen("tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		s, err := start(page, config)
		l.Close()
		if err == nil {
			s.Close()
			t.Fatal("port conflict")
		}
	}
	s, err := start(page, config)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	for _, addr := range []string{"127.0.0.1:8765", "[::1]:8765"} {
		for _, c := range []struct {
			method, host, path string
			status             int
		}{
			{"GET", host, "/", 200}, {"GET", "evil.invalid", "/", 404}, {"GET", host, "/?demo", 404}, {"GET", host, "/approve.html", 404}, {"POST", host, "/", 404}, {"GET", host, "/../admin.py", 404},
		} {
			req, _ := http.NewRequest(c.method, "http://"+addr+c.path, nil)
			req.Host = c.host
			res, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			body, err := io.ReadAll(res.Body)
			res.Body.Close()
			if err != nil || res.StatusCode != c.status || (c.status == 200 && string(body) != page) || (c.status != 200 && len(body) != 0) {
				t.Fatal(c, err)
			}
		}
	}
	cmd := exec.Command("python", "-B", "virtual.py")
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		t.Fatal(err)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	for _, addr := range []string{"127.0.0.1:8765", "[::1]:8765"} {
		if conn, err := net.Dial("tcp", addr); err == nil {
			conn.Close()
			t.Fatal("still listening")
		}
	}
}
