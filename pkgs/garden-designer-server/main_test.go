package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestPlanLifecycleAndDomainAllowlist(t *testing.T) {
	tmp := t.TempDir()
	distDir := filepath.Join(tmp, "dist")
	planDir := filepath.Join(tmp, "plan")
	if err := os.MkdirAll(distDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(distDir, "index.html"), []byte("<!doctype html><title>Garden</title>"), 0o644); err != nil {
		t.Fatal(err)
	}

	srv := newGardenServer(serverConfig{
		Host:    "127.0.0.1",
		Port:    "8095",
		DistDir: distDir,
		PlanDir: planDir,
	})
	ts := httptest.NewServer(srv.routes())
	defer ts.Close()

	// 1. Initial plan GET reports exists=false
	r1, err := http.Get(ts.URL + "/api/plan")
	if err != nil {
		t.Fatal(err)
	}
	defer r1.Body.Close()
	if r1.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", r1.StatusCode)
	}

	// 2. Save plan + markdown
	body, _ := json.Marshal(map[string]any{
		"plan":     map[string]any{"schemaVersion": 1, "valves": []any{}, "pipes": []any{}},
		"markdown": "# Cedar Vale Plan\n",
	})
	r2, err := http.Post(ts.URL+"/api/plan", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer r2.Body.Close()
	if r2.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/plan status %d", r2.StatusCode)
	}

	// 3. Save PNG snapshot
	tinyPng := base64.StdEncoding.EncodeToString([]byte{0x89, 0x50, 0x4e, 0x47})
	snapBody, _ := json.Marshal(map[string]any{"dataUrl": "data:image/png;base64," + tinyPng})
	r3, err := http.Post(ts.URL+"/api/snapshot", "application/json", bytes.NewReader(snapBody))
	if err != nil {
		t.Fatal(err)
	}
	defer r3.Body.Close()
	if r3.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/snapshot status %d", r3.StatusCode)
	}

	// 4. Reject non-allowlisted HA service domain
	badAction, _ := json.Marshal(map[string]any{"domain": "shell_command", "service": "run"})
	r4, err := http.Post(ts.URL+"/api/mammotion/action", "application/json", bytes.NewReader(badAction))
	if err != nil {
		t.Fatal(err)
	}
	defer r4.Body.Close()
	if r4.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on disallowed domain, got %d", r4.StatusCode)
	}

	// 5. SPA fallback serves index.html
	r5, err := http.Get(ts.URL + "/luba")
	if err != nil {
		t.Fatal(err)
	}
	defer r5.Body.Close()
	if r5.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on SPA fallback, got %d", r5.StatusCode)
	}
}
