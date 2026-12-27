package main

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

type serverConfig struct {
	Host           string
	Port           string
	DistDir        string
	PlanDir        string
	HaMcpBaseURL   string
	HaMcpTokenFile string
	HaMcpDirectURL string
}

type gardenServer struct {
	cfg      serverConfig
	planMu   sync.Mutex
	httpCli  *http.Client
	planJSON string
	planMD   string
	planPNG  string
}

var lubaStatusEntityIDs = []string{
	"lawn_mower.parents_luba",
	"device_tracker.parents_luba",
	"sensor.parents_luba_activity_mode",
	"sensor.parents_luba_status_summary",
	"sensor.parents_luba_last_error",
	"sensor.parents_luba_battery",
	"binary_sensor.parents_luba_charging",
	"sensor.parents_luba_progress",
	"sensor.parents_luba_mowing_speed",
	"sensor.parents_luba_wifi_rssi",
	"sensor.parents_luba_ble_rssi",
	"sensor.parents_luba_rtk_position",
	"sensor.parents_luba_lidar_positioning_status",
	"sensor.parents_luba_non_work_hours",
	"number.parents_luba_blade_height",
	"number.parents_luba_working_speed",
	"number.parents_luba_autonomous_drive_speed",
	"number.parents_luba_path_spacing",
	"number.parents_luba_cutting_path_angle",
	"number.parents_luba_edge_coverage",
	"number.parents_luba_map_offset_latitude",
	"number.parents_luba_map_offset_longitude",
	"input_number.jupiter_garden_luba_wet_turf_hold_min",
	"select.parents_luba_cutting_path_mode",
	"select.parents_luba_cutting_path_angle_mode",
	"select.parents_luba_perimeter_mowing_laps",
	"select.parents_luba_no_go_zone_mowing_laps",
	"select.parents_luba_turnaround_mode",
	"select.parents_luba_obstacle_detection",
	"switch.parents_luba_area_1",
	"switch.parents_luba_area_2",
	"switch.parents_yard_luba_vafktxfd_area_3",
	"switch.parents_yard_luba_vafktxfd_area_4",
	"switch.parents_luba_area_5",
	"switch.parents_yard_luba_vafktxfd_area_6",
	"switch.parents_yard_luba_vafktxfd_area_7",
	"switch.parents_yard_luba_vafktxfd_area_8",
	"switch.parents_yard_luba_vafktxfd_area_9",
	"switch.parents_yard_luba_vafktxfd_area_10",
}

var allowedActionDomains = map[string]bool{
	"mammotion":    true,
	"lawn_mower":   true,
	"number":       true,
	"input_number": true,
	"select":       true,
	"switch":       true,
	"button":       true,
}

func newGardenServer(cfg serverConfig) *gardenServer {
	return &gardenServer{
		cfg:      cfg,
		httpCli:  &http.Client{Timeout: 25 * time.Second},
		planJSON: filepath.Join(cfg.PlanDir, "irrigation-plan.json"),
		planMD:   filepath.Join(cfg.PlanDir, "irrigation-plan.md"),
		planPNG:  filepath.Join(cfg.PlanDir, "irrigation-plan.png"),
	}
}

func sendJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func atomicWriteFile(dest string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(dest)
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-garden-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer func() {
		_ = os.Remove(tmpName)
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, dest)
}

func mtimeMs(path string) (bool, int64) {
	st, err := os.Stat(path)
	if err != nil {
		return false, 0
	}
	return true, st.ModTime().UnixMilli()
}

func (s *gardenServer) pathsMap() map[string]string {
	return map[string]string{
		"json":     s.planJSON,
		"markdown": s.planMD,
		"snapshot": s.planPNG,
	}
}

func (s *gardenServer) resolveMcpURL() (string, error) {
	if s.cfg.HaMcpDirectURL != "" {
		return s.cfg.HaMcpDirectURL, nil
	}
	if s.cfg.HaMcpTokenFile == "" {
		return "", errors.New("HA MCP token file not configured")
	}
	raw, err := os.ReadFile(s.cfg.HaMcpTokenFile)
	if err != nil {
		return "", fmt.Errorf("read HA MCP token file: %w", err)
	}
	tok := strings.TrimSpace(string(raw))
	if tok == "" {
		return "", errors.New("HA MCP token file is empty")
	}
	if strings.HasPrefix(tok, "http://") || strings.HasPrefix(tok, "https://") {
		return tok, nil
	}
	base := strings.TrimRight(s.cfg.HaMcpBaseURL, "/")
	if strings.HasPrefix(tok, "private_") {
		return base + "/" + tok, nil
	}
	return base + "/private_" + tok, nil
}

func (s *gardenServer) callHaMcpTool(toolName string, args map[string]any) (map[string]any, error) {
	mcpURL, err := s.resolveMcpURL()
	if err != nil {
		return nil, err
	}
	rpcReq := map[string]any{
		"jsonrpc": "2.0",
		"id":      time.Now().UnixNano(),
		"method":  "tools/call",
		"params": map[string]any{
			"name":      toolName,
			"arguments": args,
		},
	}
	bodyBytes, err := json.Marshal(rpcReq)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest(http.MethodPost, mcpURL, bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")

	resp, err := s.httpCli.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("ha_mcp HTTP %d", resp.StatusCode)
	}

	rawBytes, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return nil, err
	}

	var envelope struct {
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
		Result *struct {
			IsError bool `json:"isError"`
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"result"`
	}

	parsedSSE := false
	scanner := bufio.NewScanner(bytes.NewReader(rawBytes))
	scanner.Buffer(make([]byte, 64*1024), 16<<20)
	for scanner.Scan() {
		line := scanner.Text()
		if strings.HasPrefix(line, "data: ") {
			if err := json.Unmarshal([]byte(line[6:]), &envelope); err == nil {
				parsedSSE = true
				break
			}
		}
	}
	if !parsedSSE {
		if err := json.Unmarshal(rawBytes, &envelope); err != nil {
			return nil, fmt.Errorf("decode ha_mcp envelope: %w", err)
		}
	}
	if envelope.Error != nil {
		return nil, errors.New(envelope.Error.Message)
	}
	if envelope.Result == nil || len(envelope.Result.Content) == 0 {
		return map[string]any{}, nil
	}
	txt := envelope.Result.Content[0].Text
	if envelope.Result.IsError {
		return nil, errors.New(txt)
	}
	var out map[string]any
	dec := json.NewDecoder(strings.NewReader(txt))
	dec.UseNumber()
	if err := dec.Decode(&out); err != nil {
		return map[string]any{"raw": txt}, nil
	}
	return out, nil
}

type haEntityState struct {
	State      string         `json:"state"`
	Attributes map[string]any `json:"attributes"`
}

func (s *gardenServer) fetchLubaStates() (map[string]haEntityState, error) {
	resp, err := s.callHaMcpTool("ha_get_state", map[string]any{
		"entity_id": lubaStatusEntityIDs,
	})
	if err != nil {
		return nil, err
	}
	out := make(map[string]haEntityState)
	var statesRaw any
	if d, ok := resp["data"].(map[string]any); ok {
		statesRaw = d["states"]
	}
	if statesRaw == nil {
		statesRaw = resp["states"]
	}
	if m, ok := statesRaw.(map[string]any); ok {
		for k, v := range m {
			vm, ok := v.(map[string]any)
			if !ok {
				continue
			}
			st, _ := vm["state"].(string)
			attrs, _ := vm["attributes"].(map[string]any)
			if attrs == nil {
				attrs = map[string]any{}
			}
			out[k] = haEntityState{State: st, Attributes: attrs}
		}
	}
	return out, nil
}

func (s *gardenServer) callHaService(domain, service, entityID string, data map[string]any, returnResp bool) (any, error) {
	args := map[string]any{
		"domain":          domain,
		"service":         service,
		"return_response": returnResp,
	}
	if entityID != "" {
		args["entity_id"] = entityID
	}
	if len(data) > 0 {
		args["data"] = data
	}
	resp, err := s.callHaMcpTool("ha_call_service", args)
	if err != nil {
		return nil, err
	}
	if succ, ok := resp["success"].(bool); ok && !succ {
		errMsg, _ := resp["error"].(string)
		if errMsg == "" {
			errMsg = fmt.Sprintf("%s.%s failed", domain, service)
		}
		return nil, errors.New(errMsg)
	}
	if returnResp {
		if sr, ok := resp["service_response"]; ok && sr != nil {
			return sr, nil
		}
	}
	return resp, nil
}

func parseOptFloat(s string) *float64 {
	if s == "" || s == "unknown" || s == "unavailable" {
		return nil
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	return &v
}

func asFloat64(raw any) (float64, bool) {
	switch v := raw.(type) {
	case float64:
		return v, !math.IsNaN(v) && !math.IsInf(v, 0)
	case json.Number:
		f, err := v.Float64()
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0, false
		}
		return f, true
	case string:
		f, err := strconv.ParseFloat(v, 64)
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0, false
		}
		return f, true
	default:
		return 0, false
	}
}

func (s *gardenServer) handlePlanMeta(w http.ResponseWriter, _ *http.Request) {
	exists, mtime := mtimeMs(s.planJSON)
	hasSnap, snapMtime := mtimeMs(s.planPNG)
	sendJSON(w, http.StatusOK, map[string]any{
		"exists":          exists,
		"mtimeMs":         mtime,
		"hasSnapshot":     hasSnap,
		"snapshotMtimeMs": snapMtime,
		"paths":           s.pathsMap(),
	})
}

func (s *gardenServer) handleGetPlan(w http.ResponseWriter, _ *http.Request) {
	exists, mtime := mtimeMs(s.planJSON)
	if !exists {
		sendJSON(w, http.StatusOK, map[string]any{
			"exists":  false,
			"plan":    nil,
			"mtimeMs": 0,
			"paths":   s.pathsMap(),
		})
		return
	}
	raw, err := os.ReadFile(s.planJSON)
	if err != nil {
		sendJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	var planObj any
	if err := json.Unmarshal(raw, &planObj); err != nil {
		sendJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	sendJSON(w, http.StatusOK, map[string]any{
		"exists":  true,
		"plan":    planObj,
		"mtimeMs": mtime,
		"paths":   s.pathsMap(),
	})
}

func (s *gardenServer) handlePostPlan(w http.ResponseWriter, r *http.Request) {
	s.planMu.Lock()
	defer s.planMu.Unlock()

	body, err := io.ReadAll(io.LimitReader(r.Body, 16<<20))
	if err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	var payload struct {
		Plan     json.RawMessage `json:"plan"`
		Markdown *string         `json:"markdown"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || len(payload.Plan) == 0 {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid plan payload"})
		return
	}
	var pretty bytes.Buffer
	if err := json.Indent(&pretty, payload.Plan, "", "  "); err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	pretty.WriteByte('\n')
	if err := atomicWriteFile(s.planJSON, pretty.Bytes(), 0o640); err != nil {
		sendJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if payload.Markdown != nil {
		if err := atomicWriteFile(s.planMD, []byte(*payload.Markdown), 0o640); err != nil {
			sendJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	}
	_, mtime := mtimeMs(s.planJSON)
	sendJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"mtimeMs": mtime,
		"paths":   s.pathsMap(),
	})
}

func (s *gardenServer) handlePostSnapshot(w http.ResponseWriter, r *http.Request) {
	s.planMu.Lock()
	defer s.planMu.Unlock()

	body, err := io.ReadAll(io.LimitReader(r.Body, 24<<20))
	if err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	var payload struct {
		DataURL string `json:"dataUrl"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	const prefix = "data:image/png;base64,"
	if !strings.HasPrefix(payload.DataURL, prefix) {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": "expected data:image/png;base64 payload"})
		return
	}
	pngBytes, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(payload.DataURL, prefix))
	if err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid base64 PNG"})
		return
	}
	if err := atomicWriteFile(s.planPNG, pngBytes, 0o640); err != nil {
		sendJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	_, snapMtime := mtimeMs(s.planPNG)
	sendJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"snapshotMtimeMs": snapMtime,
		"path":            s.planPNG,
	})
}

func (s *gardenServer) handleMammotionStatus(w http.ResponseWriter, _ *http.Request) {
	states, err := s.fetchLubaStates()
	if err != nil {
		sendJSON(w, http.StatusOK, map[string]any{
			"connected": false,
			"source":    "offline",
			"error":     err.Error(),
		})
		return
	}

	var tasks any = []any{}
	if tr, err := s.callHaService("mammotion", "get_tasks", "lawn_mower.parents_luba", nil, true); err == nil {
		if tm, ok := tr.(map[string]any); ok && tm["tasks"] != nil {
			tasks = tm["tasks"]
		}
	}
	var backups any = []any{}
	if br, err := s.callHaService("mammotion", "get_map_backups", "lawn_mower.parents_luba", nil, true); err == nil {
		if bm, ok := br.(map[string]any); ok && bm["backups"] != nil {
			backups = bm["backups"]
		}
	}

	areaSwitches := make([]map[string]any, 0, 10)
	for eid, st := range states {
		if strings.HasPrefix(eid, "switch.") && strings.Contains(eid, "_area_") {
			hashStr := ""
			if hv, ok := st.Attributes["hash"]; ok && hv != nil {
				switch t := hv.(type) {
				case json.Number:
					hashStr = t.String()
				case float64:
					hashStr = strconv.FormatInt(int64(t), 10)
				default:
					hashStr = fmt.Sprint(t)
				}
			}
			fn, _ := st.Attributes["friendly_name"].(string)
			if fn == "" {
				fn = eid
			}
			areaSwitches = append(areaSwitches, map[string]any{
				"entityId":     eid,
				"hash":         hashStr,
				"friendlyName": fn,
				"isOn":         st.State == "on",
			})
		}
	}

	var roverGps any
	if dt, ok := states["device_tracker.parents_luba"]; ok {
		lat, okLat := asFloat64(dt.Attributes["latitude"])
		lon, okLon := asFloat64(dt.Attributes["longitude"])
		if okLat && okLon {
			dir, _ := asFloat64(dt.Attributes["direction"])
			acc, okAcc := asFloat64(dt.Attributes["gps_accuracy"])
			if !okAcc {
				acc = 0.05
			}
			roverGps = map[string]any{
				"lat":          lat,
				"lon":          lon,
				"directionDeg": dir,
				"accuracyM":    acc,
			}
		}
	}

	getState := func(eid string) string {
		if st, ok := states[eid]; ok && st.State != "" {
			return st.State
		}
		return "unknown"
	}

	sendJSON(w, http.StatusOK, map[string]any{
		"connected":      true,
		"source":         "ha_mcp",
		"mowerState":     getState("lawn_mower.parents_luba"),
		"activityMode":   getState("sensor.parents_luba_activity_mode"),
		"statusSummary":  states["sensor.parents_luba_status_summary"].State,
		"lastError":      states["sensor.parents_luba_last_error"].State,
		"batteryPct":     parseOptFloat(states["sensor.parents_luba_battery"].State),
		"charging":       states["binary_sensor.parents_luba_charging"].State == "on",
		"progressPct":    parseOptFloat(states["sensor.parents_luba_progress"].State),
		"mowingSpeedMps": parseOptFloat(states["sensor.parents_luba_mowing_speed"].State),
		"wifiRssiDbm":    parseOptFloat(states["sensor.parents_luba_wifi_rssi"].State),
		"bleRssiDbm":     parseOptFloat(states["sensor.parents_luba_ble_rssi"].State),
		"rtkPosition":    getState("sensor.parents_luba_rtk_position"),
		"lidarStatus":    getState("sensor.parents_luba_lidar_positioning_status"),
		"roverGps":       roverGps,
		"areaSwitches":   areaSwitches,
		"settings": map[string]any{
			"bladeHeightMm":      parseOptFloat(states["number.parents_luba_blade_height"].State),
			"workingSpeedMps":    parseOptFloat(states["number.parents_luba_working_speed"].State),
			"autonomousSpeedMps": parseOptFloat(states["number.parents_luba_autonomous_drive_speed"].State),
			"pathSpacingCm":      parseOptFloat(states["number.parents_luba_path_spacing"].State),
			"cuttingAngleDeg":    parseOptFloat(states["number.parents_luba_cutting_path_angle"].State),
			"edgeCoverageM":      parseOptFloat(states["number.parents_luba_edge_coverage"].State),
			"mapOffsetLatM":      parseOptFloat(states["number.parents_luba_map_offset_latitude"].State),
			"mapOffsetLonM":      parseOptFloat(states["number.parents_luba_map_offset_longitude"].State),
			"wetTurfHoldMin":     parseOptFloat(states["input_number.jupiter_garden_luba_wet_turf_hold_min"].State),
			"cuttingPathMode":    states["select.parents_luba_cutting_path_mode"].State,
			"cuttingAngleMode":   states["select.parents_luba_cutting_path_angle_mode"].State,
			"perimeterLaps":      states["select.parents_luba_perimeter_mowing_laps"].State,
			"obstacleLaps":       states["select.parents_luba_no_go_zone_mowing_laps"].State,
			"turnaroundMode":     states["select.parents_luba_turnaround_mode"].State,
			"obstacleDetection":  states["select.parents_luba_obstacle_detection"].State,
			"nonWorkHours":       states["sensor.parents_luba_non_work_hours"].State,
		},
		"tasks":   tasks,
		"backups": backups,
	})
}

func (s *gardenServer) handleMammotionGeoJSON(w http.ResponseWriter, _ *http.Request) {
	gj, err := s.callHaService("mammotion", "get_geojson", "lawn_mower.parents_luba", nil, true)
	if err != nil {
		sendJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	sendJSON(w, http.StatusOK, map[string]any{"ok": true, "geojson": gj})
}

func (s *gardenServer) handleMammotionAction(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 4<<20))
	if err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	var payload struct {
		Domain         string         `json:"domain"`
		Service        string         `json:"service"`
		EntityID       string         `json:"entityId"`
		Data           map[string]any `json:"data"`
		ReturnResponse bool           `json:"returnResponse"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		sendJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if !allowedActionDomains[payload.Domain] {
		sendJSON(w, http.StatusBadRequest, map[string]any{
			"error": fmt.Sprintf("domain %q is not allowlisted", payload.Domain),
		})
		return
	}
	resp, err := s.callHaService(payload.Domain, payload.Service, payload.EntityID, payload.Data, payload.ReturnResponse)
	if err != nil {
		sendJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	sendJSON(w, http.StatusOK, map[string]any{"ok": true, "response": resp})
}

func (s *gardenServer) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		sendJSON(w, http.StatusOK, map[string]any{"ok": true})
	})
	mux.HandleFunc("GET /api/plan/meta", s.handlePlanMeta)
	mux.HandleFunc("GET /api/plan", s.handleGetPlan)
	mux.HandleFunc("POST /api/plan", s.handlePostPlan)
	mux.HandleFunc("POST /api/snapshot", s.handlePostSnapshot)
	mux.HandleFunc("GET /api/mammotion/status", s.handleMammotionStatus)
	mux.HandleFunc("GET /api/mammotion/geojson", s.handleMammotionGeoJSON)
	mux.HandleFunc("POST /api/mammotion/action", s.handleMammotionAction)

	fileServer := http.FileServer(http.Dir(s.cfg.DistDir))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/") {
			sendJSON(w, http.StatusNotFound, map[string]any{"error": "unknown endpoint"})
			return
		}
		clean := filepath.Clean(strings.TrimPrefix(r.URL.Path, "/"))
		if clean != "." && clean != "index.html" {
			candidate := filepath.Join(s.cfg.DistDir, clean)
			if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
				if strings.HasPrefix(r.URL.Path, "/assets/") {
					w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
				} else {
					w.Header().Set("Cache-Control", "no-cache")
				}
				fileServer.ServeHTTP(w, r)
				return
			}
			if strings.HasPrefix(r.URL.Path, "/assets/") {
				w.Header().Set("Cache-Control", "no-store")
				http.NotFound(w, r)
				return
			}
		}
		w.Header().Set("Cache-Control", "no-store")
		http.ServeFile(w, r, filepath.Join(s.cfg.DistDir, "index.html"))
	})
	return mux
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func main() {
	cfg := serverConfig{
		Host:           envOr("GARDEN_HOST", "127.0.0.1"),
		Port:           envOr("GARDEN_PORT", "8095"),
		DistDir:        envOr("GARDEN_DIST_DIR", "/mnt/europa/garden-designer/dist"),
		PlanDir:        envOr("GARDEN_PLAN_DIR", "/mnt/europa/garden-designer/plan"),
		HaMcpBaseURL:   envOr("GARDEN_HA_MCP_BASE_URL", "http://10.1.1.72:9583"),
		HaMcpTokenFile: envOr("GARDEN_HA_MCP_TOKEN_FILE", "/run/secrets/ha_mcp_token_garden"),
		HaMcpDirectURL: os.Getenv("GARDEN_HA_MCP_URL"),
	}
	srv := newGardenServer(cfg)
	addr := cfg.Host + ":" + cfg.Port
	log.Printf("garden-designer-server listening on http://%s (dist=%s plan=%s)", addr, cfg.DistDir, cfg.PlanDir)
	handler := srv.routes()
	if cfg.Host == "127.0.0.1" || cfg.Host == "localhost" {
		go func() {
			v6Srv := &http.Server{
				Addr:              "[::1]:" + cfg.Port,
				Handler:           handler,
				ReadHeaderTimeout: 10 * time.Second,
			}
			_ = v6Srv.ListenAndServe()
		}()
	}
	httpSrv := &http.Server{
		Addr:              addr,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
	}
	if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("listen %s: %v", addr, err)
	}
}
