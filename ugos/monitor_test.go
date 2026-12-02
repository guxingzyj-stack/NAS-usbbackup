package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestPlatformAndSettings(t *testing.T) {
	install, data, share := t.TempDir(), t.TempDir(), t.TempDir()
	socket := filepath.Join(t.TempDir(), "ugos.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	api := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/storage/external/disks":
			io.WriteString(w, `{"code":0,"data":{"disks":[{"model":"reader","mount_paths":["shared/usbs/uuid-1","shared/usbs/../invalid"],"partitions":[{"label":"CARD","mount_path":"shared/usbs/uuid-1"}]}]}}`)
		case "/v1/storage/shared-directories":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"directories": []map[string]string{
				{"nas_path": "/volume2/Backup", "path": share, "permission": "rw", "source": "user_granted"},
				{"nas_path": "/volume1/Photos", "path": share, "permission": "ro", "source": "user_granted"},
				{"nas_path": "/usb/Card", "path": share, "permission": "rw", "source": "external_storage"},
			}}})
		default:
			http.NotFound(w, r)
		}
	})}
	go api.Serve(listener)
	t.Cleanup(func() { api.Close() })

	platform := newPlatform(socket, install)
	sources, err := platform.sources(context.Background())
	if err != nil || len(sources) != 1 || sources[0] != (source{"uuid-1", "CARD", filepath.Join(install, "shared/usbs/uuid-1")}) {
		t.Fatalf("unexpected source list: %#v, %v", sources, err)
	}
	m, err := newMonitor(platform, data, fileRules{})
	if err != nil {
		t.Fatal(err)
	}
	call := func(method, route, role, action, body string, status int) string {
		t.Helper()
		r := httptest.NewRequest(method, apiPrefix+route, strings.NewReader(body))
		if role != "" {
			r.Header.Set("Ugreen-User-ID", "1000")
			r.Header.Set("Ugreen-User-Type", role)
		}
		r.Header.Set("X-USBBackup-Action", action)
		w := httptest.NewRecorder()
		m.ServeHTTP(w, r)
		if w.Code != status {
			t.Fatalf("%s %s returned %d instead of %d: %s", method, route, w.Code, status, w.Body)
		}
		return w.Body.String()
	}
	call("GET", "status", "", "", "", 403)
	call("GET", "status", "users", "", "", 403)
	call("GET", "status", "admin", "", "", 200)
	choices := call("GET", "target", "admin", "", "", 200)
	if !strings.Contains(choices, "/volume2/Backup") || strings.Contains(choices, "/volume1/Photos") ||
		strings.Contains(choices, "/usb/Card") || strings.Contains(choices, share) {
		t.Fatalf("unexpected target choices: %s", choices)
	}
	call("POST", "target", "admin", "", `{"volume":"/volume2/Backup"}`, 403)
	call("POST", "target", "admin", "set-volume", `{"volume":"/usb/Card"}`, 400)
	call("POST", "target", "admin", "set-volume", `{"volume":"/volume2/Backup"}`, 200)
	call("POST", "automatic", "admin", "set-automatic", `{}`, 400)
	call("POST", "automatic", "admin", "set-automatic", `{"enabled":false}`, 200)
	restarted, err := newMonitor(platform, data, fileRules{})
	if err != nil {
		t.Fatal(err)
	}
	config, generation := restarted.configuration()
	if config.Enabled || config.Volume != "/volume2/Backup" || generation != 0 {
		t.Fatalf("unexpected restored settings: %#v, %d", config, generation)
	}
	restarted.poll(context.Background(), config, generation, map[string]source{})
	if restarted.active != nil || restarted.notice != "自动备份已关闭" {
		t.Fatal("disabled monitor admitted a job")
	}
}

func TestIncrementalCopyAndInterruption(t *testing.T) {
	src, err := os.OpenRoot(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	dst, err := os.OpenRoot(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	if err := src.Mkdir("lost+found", 0755); err != nil {
		t.Fatal(err)
	}
	if err := src.Symlink("photo.JPG", "alias.JPG"); err != nil {
		t.Fatal(err)
	}
	samples := map[string]string{"photo.JPG": "photo", "notes.txt": "notes", "._photo.JPG": "metadata", "lost+found/recovered.jpg": "skip"}
	for name, value := range samples {
		if err := src.WriteFile(name, []byte(value), 0644); err != nil {
			t.Fatal(err)
		}
	}
	rules := fileRules{Media: []string{"jpg"}, Prune: []string{"lost+found"}}
	plan, total, err := makePlan(context.Background(), src, dst, rules)
	if err != nil || len(plan) != 2 || total != 10 || plan[0].target != "媒体/photo.JPG" || plan[1].target != "其它文件/notes.txt" {
		t.Fatalf("unexpected plan: %#v, %d, %v", plan, total, err)
	}
	for _, file := range plan {
		if err := copyOne(src, dst, file, func() error { return nil }, func(int) {}); err != nil {
			t.Fatal(err)
		}
	}
	repeat, _, err := makePlan(context.Background(), src, dst, rules)
	if err != nil || len(repeat) != 0 {
		t.Fatalf("unchanged source was queued again: %#v, %v", repeat, err)
	}
	larger := bytes.Repeat([]byte("a"), 512*1024)
	if err := src.WriteFile("photo.JPG", larger, 0644); err != nil {
		t.Fatal(err)
	}
	changedAt := time.Unix(1_700_000_000, 0)
	if err := src.Chtimes("photo.JPG", changedAt, changedAt); err != nil {
		t.Fatal(err)
	}
	plan, _, err = makePlan(context.Background(), src, dst, rules)
	if err != nil || len(plan) != 1 {
		t.Fatalf("changed source did not produce one copy: %#v, %v", plan, err)
	}
	copied := 0
	err = copyOne(src, dst, plan[0], func() error {
		if copied > 0 {
			return errDetached
		}
		return nil
	}, func(n int) { copied += n })
	if !errors.Is(err, errDetached) {
		t.Fatalf("interrupted copy reported %v", err)
	}
	got, err := dst.ReadFile("媒体/photo.JPG")
	if err != nil || string(got) != "photo" {
		t.Fatalf("interrupted copy replaced existing backup: %q, %v", got, err)
	}
	entries, err := os.ReadDir(filepath.Join(dst.Name(), "媒体"))
	if err != nil || len(entries) != 1 {
		t.Fatalf("partial file remains after interruption: %v, %v", entries, err)
	}
	input, err := src.ReadFile("photo.JPG")
	if err != nil || !bytes.Equal(input, larger) {
		t.Fatal("source changed during attempted backup")
	}
}
