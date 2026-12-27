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

	// 5. SPA fallback serves index.html with Cache-Control: no-store, while missing /assets/ 404s
	r5, err := http.Get(ts.URL + "/luba")
	if err != nil {
		t.Fatal(err)
	}
	defer r5.Body.Close()
	if r5.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on SPA fallback, got %d", r5.StatusCode)
	}
	if cc := r5.Header.Get("Cache-Control"); cc != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on SPA HTML, got %q", cc)
	}
	r6, err := http.Get(ts.URL + "/assets/missing.js")
	if err != nil {
		t.Fatal(err)
	}
	defer r6.Body.Close()
	if r6.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 on missing /assets/ chunk, got %d", r6.StatusCode)
	}
}

func TestMammotionStatusPreservesInt64HashAndRoverGps(t *testing.T) {
	mockMcp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Params struct {
				Name string `json:"name"`
			} `json:"params"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		var inner string
		if req.Params.Name == "ha_get_state" {
			inner = `{"data":{"states":{"lawn_mower.parents_luba":{"state":"docked","attributes":{}},"device_tracker.parents_luba":{"state":"home","attributes":{"latitude":-27.84812,"longitude":152.99123,"direction":135.5,"gps_accuracy":0.02}},"switch.parents_luba_area_1":{"state":"on","attributes":{"friendly_name":"Front Yard","hash":2503609493246582721}}}}}`
		} else {
			inner = `{"success":true,"service_response":{"tasks":[],"backups":[]}}`
		}
		resp := map[string]any{
			"jsonrpc": "2.0",
			"id":      1,
			"result": map[string]any{
				"content": []map[string]any{{"text": inner}},
			},
		}
		_ = json.NewEncoder(w).Encode(resp)
	}))
	defer mockMcp.Close()

	srv := newGardenServer(serverConfig{
		DistDir:        t.TempDir(),
		PlanDir:        t.TempDir(),
		HaMcpDirectURL: mockMcp.URL,
	})
	ts := httptest.NewServer(srv.routes())
	defer ts.Close()

	resp, err := http.Get(ts.URL + "/api/mammotion/status")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	var body struct {
		Connected    bool `json:"connected"`
		AreaSwitches []struct {
			Hash string `json:"hash"`
		} `json:"areaSwitches"`
		RoverGps *struct {
			Lat float64 `json:"lat"`
			Lon float64 `json:"lon"`
		} `json:"roverGps"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if !body.Connected || len(body.AreaSwitches) != 1 {
		t.Fatalf("unexpected status payload: %+v", body)
	}
	if body.AreaSwitches[0].Hash != "2503609493246582721" {
		t.Fatalf("int64 hash precision lost: got %q", body.AreaSwitches[0].Hash)
	}
	if body.RoverGps == nil || body.RoverGps.Lat != -27.84812 {
		t.Fatalf("roverGps missing or wrong: %+v", body.RoverGps)
	}
}
