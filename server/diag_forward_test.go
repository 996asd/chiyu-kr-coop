package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func newDiagTestClient(hub *Hub) *Client {
	c := &Client{
		remoteIP: "127.0.0.1",
		hub:      hub,
		sendCh:   make(chan outboundFrame, 32),
		done:     make(chan struct{}),
	}
	hub.TryRegisterClient(c)
	return c
}

type encodedFrame struct {
	raw []byte
	obj map[string]any
}

func drainDiagFrames(t *testing.T, c *Client) []encodedFrame {
	t.Helper()
	var out []encodedFrame
	for {
		select {
		case f := <-c.sendCh:
			b, err := f.encode()
			if err != nil {
				t.Fatalf("failed to encode outbound frame: %v", err)
			}
			var m map[string]any
			if err := json.Unmarshal(b, &m); err != nil {
				t.Fatalf("failed to decode outbound frame %q: %v", string(b), err)
			}
			out = append(out, encodedFrame{raw: b, obj: m})
		default:
			return out
		}
	}
}

func dispatchRawJSON(t *testing.T, hub *Hub, c *Client, raw string) {
	t.Helper()
	var msg IncomingMsg
	if err := json.Unmarshal([]byte(raw), &msg); err != nil {
		t.Fatalf("failed to unmarshal test JSON %q: %v", raw, err)
	}
	hub.HandleMessage(c, &msg)
}

func TestPeerModVerAndOSForwardingOnCreateAndJoin(t *testing.T) {
	hub := NewHubWithLimits(20, 50, 10, 4, 60*time.Second)
	host := newDiagTestClient(hub)
	guest := newDiagTestClient(hub)

	dispatchRawJSON(t, hub, host, `{"t":"CREATE_ROOM","name":"EnvRoom","mod_ver":"2.6.6","os":"Windows","fl_ver":"8.2.0","room":{"name":"EnvRoom","level_idx":101,"heroes":[53,54]}}`)
	if host.roomCode == "" {
		t.Fatalf("host failed to create room")
	}
	code := host.roomCode
	drainDiagFrames(t, host)

	dispatchRawJSON(t, hub, guest, `{"t":"JOIN_ROOM","code":"`+code+`","mod_ver":"2.6.6","os":"Android","fl_ver":"8.2.0"}`)
	if guest.roomCode != code {
		t.Fatalf("guest failed to join room %s", code)
	}

	guestFrames := drainDiagFrames(t, guest)
	if len(guestFrames) != 1 || guestFrames[0].obj["t"] != "ROOM_JOINED" {
		t.Fatalf("expected single ROOM_JOINED for guest, got %#v", guestFrames)
	}
	rj := guestFrames[0].obj
	if rj["mod_ver"] != "2.6.6" || rj["os"] != "Windows" {
		t.Fatalf("expected ROOM_JOINED with Host mod_ver=2.6.6 os=Windows, got mod_ver=%#v os=%#v", rj["mod_ver"], rj["os"])
	}

	hostFrames := drainDiagFrames(t, host)
	if len(hostFrames) != 1 || hostFrames[0].obj["t"] != "PEER_JOINED" {
		t.Fatalf("expected single PEER_JOINED for host, got %#v", hostFrames)
	}
	pj := hostFrames[0].obj
	if pj["mod_ver"] != "2.6.6" || pj["os"] != "Android" {
		t.Fatalf("expected PEER_JOINED with Guest mod_ver=2.6.6 os=Android, got mod_ver=%#v os=%#v", pj["mod_ver"], pj["os"])
	}

	r := hub.rooms[code]
	if r.Seats[1].ModVer != "2.6.6" || r.Seats[1].OS != "Windows" {
		t.Fatalf("unexpected P1 seat metadata: mod_ver=%q os=%q", r.Seats[1].ModVer, r.Seats[1].OS)
	}
	if r.Seats[2].ModVer != "2.6.6" || r.Seats[2].OS != "Android" {
		t.Fatalf("unexpected P2 seat metadata: mod_ver=%q os=%q", r.Seats[2].ModVer, r.Seats[2].OS)
	}
}

func TestPeerModVerAndOSFallbackFromHelloAndSanitize(t *testing.T) {
	hub := NewHubWithLimits(20, 50, 10, 4, 60*time.Second)
	host := newDiagTestClient(hub)
	guest := newDiagTestClient(hub)

	// Host provides mod_ver & dirty os only on HELLO; CREATE_ROOM omits them
	hub.HandleMessage(host, &IncomingMsg{
		Type:   "HELLO",
		Proto:  ProtocolVer,
		ModVer: "2.6.6",
		OS:     "  Windows\r\n\x00  ",
	})
	drainDiagFrames(t, host)

	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "HelloFallback",
		Room: json.RawMessage(`{"name":"HelloFallback","level_idx":101}`),
	})
	code := host.roomCode
	if code == "" {
		t.Fatalf("host failed to create room")
	}
	drainDiagFrames(t, host)

	// Guest sends oversized OS string (> 32 runes) on HELLO; JOIN_ROOM omits os
	longOS := "Android-" + strings.Repeat("X", 60)
	hub.HandleMessage(guest, &IncomingMsg{
		Type:   "HELLO",
		Proto:  ProtocolVer,
		ModVer: "2.6.6",
		OS:     longOS,
	})
	drainDiagFrames(t, guest)

	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	guestFrames := drainDiagFrames(t, guest)
	hostFrames := drainDiagFrames(t, host)

	if len(guestFrames) != 1 || guestFrames[0].obj["t"] != "ROOM_JOINED" {
		t.Fatalf("expected ROOM_JOINED, got %#v", guestFrames)
	}
	if guestFrames[0].obj["mod_ver"] != "2.6.6" || guestFrames[0].obj["os"] != "Windows" {
		t.Fatalf("expected sanitized Host telemetry from HELLO, got %#v", guestFrames[0].obj)
	}

	if len(hostFrames) != 1 || hostFrames[0].obj["t"] != "PEER_JOINED" {
		t.Fatalf("expected PEER_JOINED, got %#v", hostFrames)
	}
	gotGuestOS, _ := hostFrames[0].obj["os"].(string)
	if hostFrames[0].obj["mod_ver"] != "2.6.6" || len(gotGuestOS) != 32 || !strings.HasPrefix(gotGuestOS, "Android-") {
		t.Fatalf("expected guest os capped to 32 chars, got mod_ver=%#v os=%q (len=%d)",
			hostFrames[0].obj["mod_ver"], gotGuestOS, len(gotGuestOS))
	}

	// Disconnecting clients must prune hub.clientOS without leaks
	hub.UnregisterClient(guest)
	hub.UnregisterClient(host)
	hub.mu.Lock()
	leftover := len(hub.clientOS)
	hub.mu.Unlock()
	if leftover != 0 {
		t.Fatalf("expected hub.clientOS cleaned on disconnect, got %d leftover entries", leftover)
	}
}

func TestDesyncDiagForwardsSubVerbatimAndBounds(t *testing.T) {
	hub := NewHubWithLimits(20, 50, 10, 4, 60*time.Second)
	host := newDiagTestClient(hub)
	guest := newDiagTestClient(hub)

	hub.HandleMessage(host, &IncomingMsg{
		Type:   "CREATE_ROOM",
		Name:   "DesyncRoom",
		ModVer: "2.6.6",
		OS:     "Windows",
		Room:   json.RawMessage(`{"name":"DesyncRoom","level_idx":101}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code, ModVer: "2.6.6", OS: "Android"})
	drainDiagFrames(t, host)
	drainDiagFrames(t, guest)

	// 1. Verbatim subsystem hash forwarding (exact raw JSON preserved!)
	const wantSub = `{"econ":"3B6717E6","rng":"7AA10DD7"}`
	dispatchRawJSON(t, hub, host, `{"t":"DESYNC_DIAG","pid":1,"tick":960,"hash":"DEADBEEF","snap":"t=960 g=500","ents":"e1,e2","sub":`+wantSub+`}`)

	gFrames := drainDiagFrames(t, guest)
	if len(gFrames) != 1 {
		t.Fatalf("expected 1 forwarded DESYNC_DIAG frame, got %d", len(gFrames))
	}
	var decoded struct {
		Type string          `json:"t"`
		Pid  int             `json:"pid"`
		Tick int             `json:"tick"`
		Hash string          `json:"hash"`
		Snap string          `json:"snap"`
		Ents string          `json:"ents"`
		Sub  json.RawMessage `json:"sub"`
	}
	if err := json.Unmarshal(gFrames[0].raw, &decoded); err != nil {
		t.Fatalf("failed to unmarshal forwarded DESYNC_DIAG: %v", err)
	}
	if decoded.Type != "DESYNC_DIAG" || decoded.Pid != 1 || decoded.Tick != 960 || decoded.Hash != "DEADBEEF" || decoded.Snap != "t=960 g=500" || decoded.Ents != "e1,e2" {
		t.Fatalf("unexpected DESYNC_DIAG fields: %+v", decoded)
	}
	if string(decoded.Sub) != wantSub {
		t.Fatalf("expected verbatim sub %s, got %s", wantSub, string(decoded.Sub))
	}

	// 2. Oversized sub (> 2048 bytes) is dropped safely while forwarding core DESYNC_DIAG
	hugeSub := json.RawMessage(`{"pad":"` + strings.Repeat("Z", maxDesyncSubBytes+64) + `"}`)
	hub.HandleMessage(guest, &IncomingMsg{
		Type: "DESYNC_DIAG",
		Tick: 990,
		Hash: "11223344",
		Snap: "t=990",
		Ents: "e3",
		Sub:  hugeSub,
	})
	hFrames := drainDiagFrames(t, host)
	if len(hFrames) != 1 || hFrames[0].obj["t"] != "DESYNC_DIAG" || int(hFrames[0].obj["tick"].(float64)) != 990 {
		t.Fatalf("expected core DESYNC_DIAG forwarded despite oversized sub, got %#v", hFrames)
	}
	if _, exists := hFrames[0].obj["sub"]; exists {
		t.Fatalf("expected oversized sub (>%d bytes) to be omitted, got %#v", maxDesyncSubBytes, hFrames[0].obj["sub"])
	}

	// 3. Explicit null or malformed sub is safely omitted without failing frame encoding
	hub.HandleMessage(guest, &IncomingMsg{
		Type: "DESYNC_DIAG",
		Tick: 1020,
		Hash: "55667788",
		Sub:  json.RawMessage(`null`),
	})
	hub.HandleMessage(guest, &IncomingMsg{
		Type: "DESYNC_DIAG",
		Tick: 1050,
		Hash: "99AABBCC",
		Sub:  json.RawMessage(`{invalid`),
	})
	hFrames = drainDiagFrames(t, host)
	if len(hFrames) != 2 {
		t.Fatalf("expected 2 forwarded DESYNC_DIAG frames for null/malformed sub, got %d", len(hFrames))
	}
	for i, f := range hFrames {
		if _, exists := f.obj["sub"]; exists {
			t.Fatalf("frame %d should omit null/malformed sub, got %#v", i, f.obj["sub"])
		}
	}
}

func TestBackwardCompatWithoutOSAndSub(t *testing.T) {
	hub := NewHubWithLimits(20, 50, 10, 4, 60*time.Second)
	host := newDiagTestClient(hub)
	guest := newDiagTestClient(hub)

	// Old clients omitting "os" on CREATE_ROOM / JOIN_ROOM
	dispatchRawJSON(t, hub, host, `{"t":"CREATE_ROOM","name":"LegacyRoom","mod_ver":"2.5.13","room":{"name":"LegacyRoom","level_idx":101}}`)
	code := host.roomCode
	if code == "" {
		t.Fatalf("legacy host failed to create room")
	}
	drainDiagFrames(t, host)

	dispatchRawJSON(t, hub, guest, `{"t":"JOIN_ROOM","code":"`+code+`","mod_ver":"2.5.13"}`)
	if guest.roomCode != code {
		t.Fatalf("legacy guest failed to join room")
	}

	guestFrames := drainDiagFrames(t, guest)
	hostFrames := drainDiagFrames(t, host)
	if len(guestFrames) != 1 || guestFrames[0].obj["t"] != "ROOM_JOINED" {
		t.Fatalf("expected ROOM_JOINED for legacy guest, got %#v", guestFrames)
	}
	if guestFrames[0].obj["mod_ver"] != "2.5.13" {
		t.Fatalf("expected host mod_ver=2.5.13 on ROOM_JOINED, got %#v", guestFrames[0].obj["mod_ver"])
	}
	if _, hasOS := guestFrames[0].obj["os"]; hasOS {
		t.Fatalf("expected empty os to be omitted from ROOM_JOINED, got %#v", guestFrames[0].obj["os"])
	}

	if len(hostFrames) != 1 || hostFrames[0].obj["t"] != "PEER_JOINED" {
		t.Fatalf("expected PEER_JOINED for legacy host, got %#v", hostFrames)
	}
	if hostFrames[0].obj["mod_ver"] != "2.5.13" {
		t.Fatalf("expected guest mod_ver=2.5.13 on PEER_JOINED, got %#v", hostFrames[0].obj["mod_ver"])
	}
	if _, hasOS := hostFrames[0].obj["os"]; hasOS {
		t.Fatalf("expected empty os to be omitted from PEER_JOINED, got %#v", hostFrames[0].obj["os"])
	}

	// Legacy DESYNC_DIAG without "sub"
	dispatchRawJSON(t, hub, host, `{"t":"DESYNC_DIAG","pid":1,"tick":600,"hash":"CAFEBABE","snap":"t=600","ents":"e9"}`)
	gDiag := drainDiagFrames(t, guest)
	if len(gDiag) != 1 || gDiag[0].obj["t"] != "DESYNC_DIAG" || gDiag[0].obj["hash"] != "CAFEBABE" {
		t.Fatalf("expected legacy DESYNC_DIAG forwarded cleanly, got %#v", gDiag)
	}
	if _, hasSub := gDiag[0].obj["sub"]; hasSub {
		t.Fatalf("expected omitted sub to stay absent on forwarded DESYNC_DIAG, got %#v", gDiag[0].obj["sub"])
	}

	// Ultra-legacy clients omitting BOTH mod_ver and os
	host2 := newDiagTestClient(hub)
	guest2 := newDiagTestClient(hub)
	dispatchRawJSON(t, hub, host2, `{"t":"CREATE_ROOM","name":"MinimalRoom"}`)
	drainDiagFrames(t, host2)
	dispatchRawJSON(t, hub, guest2, `{"t":"JOIN_ROOM","code":"`+host2.roomCode+`"}`)
	g2 := drainDiagFrames(t, guest2)
	h2 := drainDiagFrames(t, host2)
	if len(g2) != 1 || len(h2) != 1 {
		t.Fatalf("expected clean minimal join, got g2=%#v h2=%#v", g2, h2)
	}
	for _, key := range []string{"mod_ver", "os"} {
		if _, ok := g2[0].obj[key]; ok {
			t.Fatalf("expected %q omitted on minimal ROOM_JOINED, got %#v", key, g2[0].obj[key])
		}
		if _, ok := h2[0].obj[key]; ok {
			t.Fatalf("expected %q omitted on minimal PEER_JOINED, got %#v", key, h2[0].obj[key])
		}
	}
}
