package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestReadLineLimitedAntiOOM(t *testing.T) {
	// Normal short line
	r := bufio.NewReaderSize(strings.NewReader("{\"t\":\"PING\"}\n"), 16)
	line, err := readLineLimited(r, 128)
	if err != nil || string(line) != "{\"t\":\"PING\"}\n" {
		t.Fatalf("short line failed: err=%v line=%q", err, string(line))
	}

	// Multi-chunk line under limit
	payload := strings.Repeat("a", 100) + "\n"
	r = bufio.NewReaderSize(strings.NewReader(payload), 16)
	line, err = readLineLimited(r, 128)
	if err != nil || len(line) != 101 {
		t.Fatalf("multi-chunk failed: err=%v len=%d", err, len(line))
	}

	// Oversized garbage stream without newline MUST abort immediately at limit
	flood := bytes.Repeat([]byte("X"), 4096)
	r = bufio.NewReaderSize(bytes.NewReader(flood), 64)
	_, err = readLineLimited(r, 256)
	if !errors.Is(err, errFrameTooLarge) {
		t.Fatalf("expected errFrameTooLarge, got %v", err)
	}
}

func TestPerIPLimitsAndSakuraLoopbackExemption(t *testing.T) {
	hub := NewHubWithLimits(50, 100, 2, 2, 60*time.Second)

	// Non-loopback IP capped at maxPerIP=2
	c1 := &Client{remoteIP: "203.0.113.10", hub: hub, sendCh: make(chan outboundFrame, 8), done: make(chan struct{})}
	c2 := &Client{remoteIP: "203.0.113.10", hub: hub, sendCh: make(chan outboundFrame, 8), done: make(chan struct{})}
	c3 := &Client{remoteIP: "203.0.113.10", hub: hub, sendCh: make(chan outboundFrame, 8), done: make(chan struct{})}
	if _, reason := hub.TryRegisterClient(c1); reason != "" {
		t.Fatalf("c1 unexpected reject: %s", reason)
	}
	if _, reason := hub.TryRegisterClient(c2); reason != "" {
		t.Fatalf("c2 unexpected reject: %s", reason)
	}
	if _, reason := hub.TryRegisterClient(c3); reason == "" {
		t.Fatalf("c3 should have been rejected by per-IP cap")
	}
	hub.UnregisterClient(c1)
	if _, reason := hub.TryRegisterClient(c3); reason != "" {
		t.Fatalf("c3 should succeed after c1 disconnected: %s", reason)
	}

	// Loopback (SakuraFrp 17780 local reverse proxy) must NOT be blocked by maxPerIP=2
	for i := 0; i < 6; i++ {
		lc := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 8), done: make(chan struct{})}
		if _, reason := hub.TryRegisterClient(lc); reason != "" {
			t.Fatalf("loopback client %d should be exempt from per-IP cap, got: %s", i, reason)
		}
	}
}

func TestCreateRoomCooldownPerIPCapAndSanitize(t *testing.T) {
	if got := sanitizeLabel("  \r\n测试房\x00名  ", 4, "fb"); got != "测试房名" {
		t.Fatalf("sanitizeLabel mismatch: got %q", got)
	}
	if got := sanitizeLabel("   \t\r\n ", 8, "fallback"); got != "fallback" {
		t.Fatalf("sanitizeLabel fallback mismatch: got %q", got)
	}

	hub := NewHubWithLimits(50, 100, 10, 2, 60*time.Second)
	mkClient := func(ip string) *Client {
		c := &Client{remoteIP: ip, hub: hub, sendCh: make(chan outboundFrame, 16), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}

	c1 := mkClient("198.51.100.5")
	hub.HandleMessage(c1, &IncomingMsg{Type: "CREATE_ROOM", Name: "Room1\r\nBad"})
	if c1.roomCode == "" {
		t.Fatalf("c1 failed to create first room")
	}
	// Immediate second CREATE_ROOM from same client hits 2s cooldown
	oldCode := c1.roomCode
	hub.HandleMessage(c1, &IncomingMsg{Type: "CREATE_ROOM", Name: "RoomSpam"})
	if c1.roomCode != oldCode {
		t.Fatalf("expected cooldown to prevent immediate second CREATE_ROOM")
	}

	// Second & third distinct clients from same public IP: maxRoomsPerIP=2 allows c2, blocks c3
	c2 := mkClient("198.51.100.5")
	hub.HandleMessage(c2, &IncomingMsg{Type: "CREATE_ROOM", Name: "Room2"})
	if c2.roomCode == "" {
		t.Fatalf("c2 should succeed within maxRoomsPerIP=2")
	}
	c3 := mkClient("198.51.100.5")
	hub.HandleMessage(c3, &IncomingMsg{Type: "CREATE_ROOM", Name: "Room3"})
	if c3.roomCode != "" {
		t.Fatalf("c3 should be blocked by maxRoomsPerIP=2, got room %s", c3.roomCode)
	}
}

func TestSetGuestReinfPatch(t *testing.T) {
	hub := NewHubWithLimits(50, 100, 10, 4, 60*time.Second)
	mkClient := func(ip string) *Client {
		c := &Client{remoteIP: ip, hub: hub, sendCh: make(chan outboundFrame, 16), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	host := mkClient("127.0.0.1")
	guest := mkClient("127.0.0.1")
	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "ReinfTest",
		Room: json.RawMessage(`{"name":"ReinfTest","heroes":[53,54],"reinforcements":["reinforcement_g4_dark","default_reinforcement"],"cataclysm":"fireball_g6","max_tech":true}`),
	})
	if host.roomCode == "" {
		t.Fatalf("host failed to create room")
	}
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: host.roomCode})
	if guest.roomCode != host.roomCode {
		t.Fatalf("guest failed to join room")
	}
	h2 := 65
	lvl := 142
	hub.HandleMessage(guest, &IncomingMsg{Type: "SET_GUEST", HeroIdx: &h2, Reinf: "reinforcement_g5_royal", LevelIdx: &lvl})

	r := hub.rooms[host.roomCode]
	var roomMap map[string]any
	if err := json.Unmarshal(r.RoomJSON, &roomMap); err != nil {
		t.Fatalf("unmarshal room JSON failed: %v", err)
	}
	reinfs, ok := roomMap["reinforcements"].([]any)
	if !ok || len(reinfs) != 2 || reinfs[0] != "reinforcement_g4_dark" || reinfs[1] != "reinforcement_g5_royal" {
		t.Fatalf("unexpected reinforcements after SET_GUEST: %#v", roomMap["reinforcements"])
	}
	heroes, ok := roomMap["heroes"].([]any)
	if !ok || len(heroes) != 2 || int(heroes[1].(float64)) != 65 {
		t.Fatalf("unexpected heroes after SET_GUEST: %#v", roomMap["heroes"])
	}
	if int(roomMap["level_idx"].(float64)) != 142 || r.Meta.LevelIdx != 142 {
		t.Fatalf("unexpected level_idx after guest stage pick: map=%v meta=%d", roomMap["level_idx"], r.Meta.LevelIdx)
	}
}

func TestLobbyReconnectAndExplicitLeave(t *testing.T) {
	hub := NewHubWithLimits(50, 100, 10, 4, 60*time.Second)
	hub.lobbyReconnectGrace = 2 * time.Second
	mkClient := func(ip string) *Client {
		c := &Client{remoteIP: ip, hub: hub, sendCh: make(chan outboundFrame, 32), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drainLast := func(c *Client) map[string]any {
		var last []byte
		for {
			select {
			case f := <-c.sendCh:
				last, _ = f.encode()
			default:
				if len(last) == 0 {
					return nil
				}
				var m map[string]any
				_ = json.Unmarshal(last, &m)
				return m
			}
		}
	}

	host := mkClient("127.0.0.1")
	guest := mkClient("127.0.0.1")
	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "ReconnectLobby",
		Room: json.RawMessage(`{"name":"ReconnectLobby","level_idx":101,"heroes":[53,54]}`),
	})
	code := host.roomCode
	r := hub.rooms[code]
	hostToken := r.Seats[1].Token
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	drainLast(host)
	drainLast(guest)

	// Unexpected TCP drop by Host in lobby must hold the room and notify P2 peer_connected=false
	hub.UnregisterClient(host)
	if hub.rooms[code] == nil {
		t.Fatalf("room %s should be held during lobby reconnect grace", code)
	}
	gMsg := drainLast(guest)
	if gMsg == nil || gMsg["t"] != "ROOM_STATE" || gMsg["peer_connected"] != false {
		t.Fatalf("expected ROOM_STATE peer_connected=false for guest, got %#v", gMsg)
	}

	// Host reconnects cleanly into lobby with saved token
	host2 := mkClient("127.0.0.1")
	hub.HandleMessage(host2, &IncomingMsg{Type: "RECONNECT", Code: code, Pid: 1, Token: hostToken})
	if host2.roomCode != code || host2.pid != 1 {
		t.Fatalf("host2 failed to rejoin lobby room: code=%s pid=%d", host2.roomCode, host2.pid)
	}
	var sawRejoined bool
	for {
		select {
		case f := <-host2.sendCh:
			b, _ := f.encode()
			var m map[string]any
			_ = json.Unmarshal(b, &m)
			if m["t"] == "ROOM_REJOINED" && m["peer_connected"] == true {
				sawRejoined = true
			}
		default:
			goto doneRead
		}
	}
doneRead:
	if !sawRejoined {
		t.Fatalf("host2 did not receive ROOM_REJOINED with peer_connected=true")
	}

	// Explicit LEAVE_ROOM by guest keeps Host room open
	hub.HandleMessage(guest, &IncomingMsg{Type: "LEAVE_ROOM"})
	if hub.rooms[code] == nil || r.Seats[2] != nil {
		t.Fatalf("guest explicit LEAVE_ROOM should keep host room open and clear P2 seat")
	}

	// Explicit LEAVE_ROOM by host closes room immediately
	hub.HandleMessage(host2, &IncomingMsg{Type: "LEAVE_ROOM"})
	if hub.rooms[code] != nil {
		t.Fatalf("host explicit LEAVE_ROOM should close room immediately")
	}
}

func TestDirectChainNextStageAndMatchFlow(t *testing.T) {
	hub := NewHubWithLimits(50, 100, 10, 4, 60*time.Second)
	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 32), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drainAll := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()

	// SERVER_HELLO advertises direct_next_ok and stats_flow_ok
	hub.HandleMessage(host, &IncomingMsg{Type: "HELLO", Proto: ProtocolVer})
	msgs := drainAll(host)
	if len(msgs) == 0 || msgs[0]["t"] != "SERVER_HELLO" || msgs[0]["direct_next_ok"] != true || msgs[0]["stats_flow_ok"] != true {
		t.Fatalf("expected SERVER_HELLO with direct_next_ok=true & stats_flow_ok=true, got %#v", msgs)
	}

	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "ChainRoom",
		Room: json.RawMessage(`{"name":"ChainRoom","level_idx":45,"heroes":[53,54]}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	drainAll(host)
	drainAll(guest)

	// Start Match #1 (level 45)
	hub.HandleMessage(host, &IncomingMsg{
		Type: "START_MATCH",
		Cfg:  json.RawMessage(`{"match_id":"m1","level_idx":45,"seed":111,"turn_ticks":3,"input_delay_turns":2}`),
	})
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "m1"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "m1"})
	r := hub.rooms[code]
	if r.Status != "running" || r.MatchID != "m1" {
		t.Fatalf("expected running m1, got status=%s match_id=%s", r.Status, r.MatchID)
	}
	drainAll(host)
	drainAll(guest)

	// Host sends MATCH_FLOW stats_open / stats_close -> relayed to Guest
	curLvl := 45
	hub.HandleMessage(host, &IncomingMsg{Type: "MATCH_FLOW", Pid: 1, Action: "stats_open", LevelIdx: &curLvl})
	hub.HandleMessage(host, &IncomingMsg{Type: "MATCH_FLOW", Pid: 1, Action: "stats_close", LevelIdx: &curLvl})
	gFlowMsgs := drainAll(guest)
	if len(gFlowMsgs) != 2 || gFlowMsgs[0]["action"] != "stats_open" || gFlowMsgs[1]["action"] != "stats_close" {
		t.Fatalf("expected stats_open & stats_close relayed to guest, got %#v", gFlowMsgs)
	}

	// Guest sends MATCH_FLOW next with auto=false -> relayed to Host with auto=false preserved
	nxt := 46
	autoFalse := false
	hub.HandleMessage(guest, &IncomingMsg{Type: "MATCH_FLOW", Pid: 2, Action: "next", LevelIdx: &nxt, Auto: &autoFalse})
	hMsgs := drainAll(host)
	if len(hMsgs) != 1 || hMsgs[0]["t"] != "MATCH_FLOW" || hMsgs[0]["action"] != "next" ||
		int(hMsgs[0]["level_idx"].(float64)) != 46 || hMsgs[0]["auto"] != false {
		t.Fatalf("expected relayed MATCH_FLOW(next, auto=false) to host, got %#v", hMsgs)
	}

	// Host directly chains START_MATCH (level 46, m2) while r.Status == "running" (NO RETURN_LOBBY!)
	hub.HandleMessage(host, &IncomingMsg{
		Type:        "START_MATCH",
		DirectChain: true,
		Cfg:         json.RawMessage(`{"match_id":"m2","level_idx":46,"seed":222,"turn_ticks":3,"input_delay_turns":2}`),
	})
	if r.Status != "loading" || r.MatchID != "m2" || r.Meta.LevelIdx != 46 {
		t.Fatalf("direct chain failed: status=%s match_id=%s level=%d", r.Status, r.MatchID, r.Meta.LevelIdx)
	}
	drainAll(host)
	drainAll(guest)

	// Late trailing TURN from Match #1 while loading m2 must be silently dropped
	staleTurn := 650
	hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &staleTurn, Cmds: json.RawMessage(`[]`)})
	if r.Turns[650] != nil || len(drainAll(host)) != 0 {
		t.Fatalf("stale TURN during loading must be dropped")
	}

	// Stale LOAD_DONE from m1 must be ignored; m2 LOAD_DONE starts m2 with match_id=m2
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "m1"})
	if r.Seats[2].Loaded {
		t.Fatalf("stale LOAD_DONE(m1) should have been ignored")
	}
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "m2"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "m2"})
	if r.Status != "running" {
		t.Fatalf("expected running after m2 LOAD_DONE, got %s", r.Status)
	}
	bMsgs := drainAll(guest)
	if len(bMsgs) != 1 || bMsgs[0]["t"] != "BEGIN_SIM" || bMsgs[0]["match_id"] != "m2" {
		t.Fatalf("expected BEGIN_SIM(m2), got %#v", bMsgs)
	}
}

func TestRoomChatRelaySanitizeAndRateLimit(t *testing.T) {
	hub := NewHubWithLimits(10, 50, 10, 4, 30*time.Second)
	mkClient := func() *Client {
		c := &Client{
			id:       hub.nextClientID + 1,
			remoteIP: "127.0.0.1",
			hub:      hub,
			sendCh:   make(chan outboundFrame, 64),
			done:     make(chan struct{}),
		}
		hub.nextClientID++
		return c
	}
	drainAll := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()

	// SERVER_HELLO advertises chat_ok=true
	hub.HandleMessage(host, &IncomingMsg{Type: "HELLO", Proto: ProtocolVer})
	hello := drainAll(host)
	if len(hello) == 0 || hello[0]["t"] != "SERVER_HELLO" || hello[0]["chat_ok"] != true {
		t.Fatalf("expected SERVER_HELLO with chat_ok=true, got %#v", hello)
	}

	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "ChatRoom",
		Room: json.RawMessage(`{"name":"ChatRoom","level_idx":101,"heroes":[53,54]}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	drainAll(host)
	drainAll(guest)

	// P1 -> P2 with control chars & newlines sanitized
	hub.HandleMessage(host, &IncomingMsg{Type: "CHAT", Text: "  补防空!\r\n\x00救一下\t  "})
	gMsgs := drainAll(guest)
	if len(gMsgs) != 1 || gMsgs[0]["t"] != "CHAT" || int(gMsgs[0]["pid"].(float64)) != 1 || gMsgs[0]["text"] != "补防空!  救一下" {
		t.Fatalf("unexpected relayed chat to guest: %#v", gMsgs)
	}

	// Empty / whitespace-only dropped
	hub.HandleMessage(guest, &IncomingMsg{Type: "CHAT", Text: "  \r\n\t\x00  "})
	if len(drainAll(host)) != 0 {
		t.Fatalf("empty chat should be ignored")
	}

	// Long UTF-8 Chinese string truncated cleanly on rune boundary <= 240 bytes
	longZH := ""
	for i := 0; i < 120; i++ {
		longZH += "王"
	}
	hub.HandleMessage(guest, &IncomingMsg{Type: "CHAT", Text: longZH})
	hMsgs := drainAll(host)
	if len(hMsgs) != 1 || hMsgs[0]["t"] != "CHAT" {
		t.Fatalf("expected truncated chat relayed to host, got %#v", hMsgs)
	}
	gotText := hMsgs[0]["text"].(string)
	if len(gotText) != 240 || len(gotText)%3 != 0 {
		t.Fatalf("expected clean 240-byte Chinese truncation, got len=%d", len(gotText))
	}

	// Rate limit: 12 msgs in 5s allowed (1 already sent by guest), 13th dropped
	for i := 0; i < 15; i++ {
		hub.HandleMessage(guest, &IncomingMsg{Type: "CHAT", Text: "hi"})
	}
	rateMsgs := drainAll(host)
	if len(rateMsgs) != 11 {
		t.Fatalf("expected exactly 11 more relayed msgs before rate limit (total 12), got %d", len(rateMsgs))
	}
}

func TestGuestRoomPatchWhitelistAndCataclysmGuard(t *testing.T) {
	hub := NewHubWithLimits(10, 50, 10, 4, 30*time.Second)
	mkClient := func() *Client {
		c := &Client{
			id:       hub.nextClientID + 1,
			remoteIP: "127.0.0.1",
			hub:      hub,
			sendCh:   make(chan outboundFrame, 64),
			done:     make(chan struct{}),
		}
		hub.nextClientID++
		return c
	}
	drainAll := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()

	// SERVER_HELLO advertises guest_patch_ok=true
	hub.HandleMessage(host, &IncomingMsg{Type: "HELLO", Proto: ProtocolVer})
	hello := drainAll(host)
	if len(hello) == 0 || hello[0]["guest_patch_ok"] != true {
		t.Fatalf("expected SERVER_HELLO with guest_patch_ok=true, got %#v", hello)
	}

	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "FreeRoom",
		Room: json.RawMessage(`{"name":"FreeRoom","level_idx":101,"level_difficulty":2,"econ_mode":"independent","tower_mode":"owned","cataclysm":"fireball_g6","max_tech":true,"tower_era":"all","auto_next_stage":true,"input_delay_turns":2,"heroes":[53,54],"towers":[1,2,3],"hero_skills":{"p1":{"mode":"custom","hero":53,"levels":{"ultimate":0}},"p2":{"mode":"auto"}}}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	drainAll(host)
	drainAll(guest)

	// Guest patches all allowed fields + attempts forbidden cataclysm & hero_skills.p1 overwrite
	hub.HandleMessage(guest, &IncomingMsg{
		Type: "SET_GUEST",
		RoomPatch: json.RawMessage(`{
			"level_idx": 251,
			"level_difficulty": 4,
			"econ_mode": "shared",
			"tower_mode": "open",
			"auto_next_stage": false,
			"max_tech": false,
			"tower_era": "modern",
			"input_delay_turns": 4,
			"towers": [5, 10, 20, 59, 999, 5],
			"hero_skills_p2": {"mode":"custom","hero":54,"levels":{"ultimate":0}},
			"cataclysm": "thunder_g3",
			"heroes": [1, 2],
			"name": "Hacked"
		}`),
	})

	r := hub.rooms[code]
	var rm map[string]any
	if err := json.Unmarshal(r.RoomJSON, &rm); err != nil {
		t.Fatalf("unmarshal RoomJSON failed: %v", err)
	}
	if int(rm["level_idx"].(float64)) != 251 || int(rm["level_difficulty"].(float64)) != 4 {
		t.Fatalf("expected level_idx=251 diff=4, got %#v", rm)
	}
	if rm["econ_mode"] != "shared" || rm["tower_mode"] != "open" || rm["auto_next_stage"] != false || rm["max_tech"] != false {
		t.Fatalf("expected allowed toggles updated, got %#v", rm)
	}
	if rm["tower_era"] != "modern" || int(rm["input_delay_turns"].(float64)) != 4 {
		t.Fatalf("expected tower_era=modern delay=4, got %#v", rm)
	}
	tw := rm["towers"].([]any)
	if len(tw) != 4 || int(tw[3].(float64)) != 59 {
		t.Fatalf("expected deduplicated valid towers [5,10,20,59], got %#v", tw)
	}
	// Forbidden fields MUST remain Host's originals
	if rm["cataclysm"] != "fireball_g6" || rm["name"] != "FreeRoom" {
		t.Fatalf("forbidden cataclysm/name modified by guest! got %#v", rm)
	}
	hs := rm["hero_skills"].(map[string]any)
	p1 := hs["p1"].(map[string]any)
	p2 := hs["p2"].(map[string]any)
	if p1["mode"] != "custom" || p2["mode"] != "custom" {
		t.Fatalf("expected p1 preserved and p2 updated, got hs=%#v", hs)
	}
}

func TestGuestWeakNetDelayTierWhitelist500And600ms(t *testing.T) {
	if ServerVersion != "2.6.6" || ProtocolVer != 3 {
		t.Fatalf("expected ServerVersion=2.6.6 ProtocolVer=3, got %s/%d", ServerVersion, ProtocolVer)
	}

	roomMap := map[string]any{"input_delay_turns": 2}
	for _, valid := range []int{2, 3, 4, 6, 9, 12} {
		patch, _ := json.Marshal(map[string]any{"input_delay_turns": valid})
		if !applyGuestRoomPatch(roomMap, patch, nil) {
			t.Fatalf("expected delay tier %d to be accepted", valid)
		}
		if roomMap["input_delay_turns"] != valid {
			t.Fatalf("expected input_delay_turns=%d, got %#v", valid, roomMap["input_delay_turns"])
		}
	}
	// Invalid delay tiers must be silently rejected
	roomMap["input_delay_turns"] = 9
	for _, bad := range []int{-1, 0, 1, 5, 7, 8, 10, 15, 99} {
		patch, _ := json.Marshal(map[string]any{"input_delay_turns": bad})
		if applyGuestRoomPatch(roomMap, patch, nil) {
			t.Fatalf("expected invalid delay tier %d to be rejected", bad)
		}
		if roomMap["input_delay_turns"] != 9 {
			t.Fatalf("delay tier mutated by invalid value %d: got %#v", bad, roomMap["input_delay_turns"])
		}
	}
}

func TestBoundedSparseHistoryConvergenceAndReconnect(t *testing.T) {
	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 256), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()
	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "SparseRoom",
		Room: json.RawMessage(`{"name":"SparseRoom","level_idx":101}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	r := hub.rooms[code]
	guestToken := r.Seats[2].Token

	hub.HandleMessage(host, &IncomingMsg{
		Type: "START_MATCH",
		Cfg:  json.RawMessage(`{"match_id":"sp1","level_idx":101,"seed":777,"turn_ticks":3,"input_delay_turns":2}`),
	})
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "sp1"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "sp1"})
	if len(r.Turns) != 0 || r.HighestCompleteTurn != 1 {
		t.Fatalf("expected empty initial r.Turns and HighestCompleteTurn=1, got len=%d hct=%d", len(r.Turns), r.HighestCompleteTurn)
	}
	drain(host)
	drain(guest)

	// Simulate 1000 turns: 95% empty, 5% non-empty (mix of P1-only, P2-only, and both)
	expectedNonEmpty := 0
	for turn := 2; turn <= 1001; turn++ {
		c1 := json.RawMessage(`[]`)
		c2 := json.RawMessage(`[]`)
		if turn%40 == 0 {
			c1 = json.RawMessage(`[{"op":"build","id":1}]`)
			expectedNonEmpty++
		} else if turn%40 == 13 {
			c2 = json.RawMessage(`[{"op":"hero_move","wx":120,"wy":240}]`)
			expectedNonEmpty++
		} else if turn%40 == 27 {
			c1 = json.RawMessage(`[{"op":"wave"}]`)
			c2 = json.RawMessage(`[{"op":"ping","wx":300,"wy":400}]`)
			expectedNonEmpty++
		}
		tID := turn
		hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &tID, Cmds: c1})
		hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &tID, Cmds: c2})
		// Drain sendCh periodically so channel doesn't fill during test
		if turn%50 == 0 {
			drain(host)
			drain(guest)
		}
	}
	drain(host)
	drain(guest)

	if r.HighestCompleteTurn != 1001 {
		t.Fatalf("expected HighestCompleteTurn=1001, got %d", r.HighestCompleteTurn)
	}
	if len(r.Turns) != 0 {
		t.Fatalf("expected r.Turns converged to 0 entries after completion, got %d", len(r.Turns))
	}
	if len(r.History) != expectedNonEmpty {
		t.Fatalf("expected %d sparse history entries, got %d", expectedNonEmpty, len(r.History))
	}
	if r.HistoryBytes <= 0 || r.HistoryBytes > 16*1024 {
		t.Fatalf("unexpected HistoryBytes for 1000 sparse turns: %d", r.HistoryBytes)
	}

	// Duplicate/already-completed turn MUST NOT leak back into r.Turns
	dupTurn := 500
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &dupTurn, Cmds: json.RawMessage(`[{"op":"dup"}]`)})
	if len(r.Turns) != 0 {
		t.Fatalf("duplicate finalized turn leaked into r.Turns: len=%d", len(r.Turns))
	}

	// Add one in-flight turn (1002) from P1 only, then drop P2 and reconnect
	inFlight := 1002
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &inFlight, Cmds: json.RawMessage(`[{"op":"spell","wx":50,"wy":60}]`)})
	if len(r.Turns) != 1 {
		t.Fatalf("expected 1 in-flight turn in r.Turns, got %d", len(r.Turns))
	}
	drain(host)
	drain(guest)

	hub.UnregisterClient(guest)
	guest2 := mkClient()
	hub.HandleMessage(guest2, &IncomingMsg{Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken})
	recMsgs := drain(guest2)
	if len(recMsgs) == 0 || recMsgs[0]["t"] != "RECONNECT_STATE" {
		t.Fatalf("expected RECONNECT_STATE, got %#v", recMsgs)
	}
	rs := recMsgs[0]
	if int(rs["target_turn"].(float64)) != 1001 {
		t.Fatalf("expected target_turn=1001, got %#v", rs["target_turn"])
	}
	turnsSlice, ok := rs["turns"].([]any)
	if !ok || len(turnsSlice) != expectedNonEmpty {
		t.Fatalf("expected %d sparse reconnect turns, got %d", expectedNonEmpty, len(turnsSlice))
	}
	firstT := turnsSlice[0].(map[string]any)
	if int(firstT["turn"].(float64)) != 13 || firstT["c2"] == nil || firstT["c1"] != nil {
		t.Fatalf("unexpected first sparse turn: %#v", firstT)
	}
	extraSlice, ok := rs["extra_turns"].([]any)
	if !ok || len(extraSlice) != 1 {
		t.Fatalf("expected 1 extra_turn (turn 1002), got %#v", rs["extra_turns"])
	}
	ex0 := extraSlice[0].(map[string]any)
	if int(ex0["turn"].(float64)) != 1002 || int(ex0["pid"].(float64)) != 1 {
		t.Fatalf("unexpected extra_turn[0]: %#v", ex0)
	}
}

func TestTurnBoundsPayloadLimitsAndHistoryCap(t *testing.T) {
	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 256), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()

	// 1. Oversized RoomJSON (> 64 KB) rejected on CREATE_ROOM
	hugeRoom := json.RawMessage(`{"name":"Big","pad":"` + strings.Repeat("A", maxRoomJSONBytes+100) + `"}`)
	hub.HandleMessage(host, &IncomingMsg{Type: "CREATE_ROOM", Name: "Big", Room: hugeRoom})
	if host.roomCode != "" {
		t.Fatalf("oversized RoomJSON should be rejected on CREATE_ROOM")
	}
	errs := drain(host)
	if len(errs) == 0 || errs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR for oversized CREATE_ROOM, got %#v", errs)
	}

	// Create normal room & join
	host.lastCreateRoom = time.Time{}
	hub.HandleMessage(host, &IncomingMsg{Type: "CREATE_ROOM", Name: "CapRoom", Room: json.RawMessage(`{"name":"CapRoom","level_idx":101}`)})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	drain(host)
	drain(guest)

	// 2. Oversized RoomJSON (> 64 KB) rejected on UPDATE_ROOM
	r := hub.rooms[code]
	origRoomLen := len(r.RoomJSON)
	hub.HandleMessage(host, &IncomingMsg{Type: "UPDATE_ROOM", Room: hugeRoom})
	if len(r.RoomJSON) != origRoomLen {
		t.Fatalf("oversized RoomJSON mutated room on UPDATE_ROOM")
	}
	if msgs := drain(host); len(msgs) == 0 || msgs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR for oversized UPDATE_ROOM, got %#v", msgs)
	}

	// Start match
	hub.HandleMessage(host, &IncomingMsg{
		Type: "START_MATCH",
		Cfg:  json.RawMessage(`{"match_id":"cap1","level_idx":101,"seed":1,"turn_ticks":3,"input_delay_turns":2}`),
	})
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "cap1"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "cap1"})
	drain(host)
	drain(guest)

	// 3. Reject negative turnID and jump-ahead turnID > HighestCompleteTurn + 256
	neg := -1
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &neg, Cmds: json.RawMessage(`[]`)})
	jump := r.HighestCompleteTurn + maxTurnAheadWindow + 1
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &jump, Cmds: json.RawMessage(`[]`)})
	if len(r.Turns) != 0 {
		t.Fatalf("out-of-window turns must not enter r.Turns, got len=%d", len(r.Turns))
	}
	if len(drain(host)) != 2 || len(drain(guest)) != 0 {
		t.Fatalf("expected 2 ERRORs to host and 0 relays to guest for out-of-window turns")
	}

	// 4. Reject oversized TURN.cmds (> 64 KB)
	t2 := 2
	hugeCmds := json.RawMessage(`[{"pad":"` + strings.Repeat("Z", maxTurnCmdsBytes+64) + `"}]`)
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &t2, Cmds: hugeCmds})
	if len(r.Turns) != 0 || len(drain(guest)) != 0 {
		t.Fatalf("oversized TURN.cmds should be rejected without storing or relaying")
	}
	if msgs := drain(host); len(msgs) == 0 || msgs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR for oversized TURN.cmds, got %#v", msgs)
	}

	// 5. Enforce 8 MB per-room HistoryBytes cap cleanly without OOM
	bigValidCmds := json.RawMessage(`[{"pad":"` + strings.Repeat("B", 60*1024) + `"}]`)
	for turn := 2; turn <= 160; turn++ {
		tid := turn
		hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &tid, Cmds: bigValidCmds})
		hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &tid, Cmds: json.RawMessage(`[]`)})
		drain(host)
		drain(guest)
	}
	if r.HistoryBytes > maxRoomHistoryBytes {
		t.Fatalf("HistoryBytes exceeded 8 MB cap: %d > %d", r.HistoryBytes, maxRoomHistoryBytes)
	}
	if !r.HistoryCapped {
		t.Fatalf("expected HistoryCapped=true after >9MB of non-empty turns")
	}
	// Once HistoryCapped is true, subsequent small turns must NOT be appended (no turn gaps!)
	cappedLen, cappedBytes := len(r.History), r.HistoryBytes
	t161 := 161
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &t161, Cmds: json.RawMessage(`[{"op":"x"}]`)})
	hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &t161, Cmds: json.RawMessage(`[]`)})
	drain(host)
	drain(guest)
	if len(r.History) != cappedLen || r.HistoryBytes != cappedBytes {
		t.Fatalf("expected no further history appends after HistoryCapped: len %d->%d bytes %d->%d",
			cappedLen, len(r.History), cappedBytes, r.HistoryBytes)
	}
	if len(r.Turns) != 0 || r.HighestCompleteTurn != 161 {
		t.Fatalf("expected live turns still advancing cleanly after cap: len=%d hct=%d", len(r.Turns), r.HighestCompleteTurn)
	}

	// Cold reconnect after HistoryCapped must return honest ERROR rather than incomplete history
	guestToken := r.Seats[2].Token
	hub.UnregisterClient(guest)
	guest2 := mkClient()
	hub.HandleMessage(guest2, &IncomingMsg{Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken})
	if msgs := drain(guest2); len(msgs) == 0 || msgs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR on cold reconnect when HistoryCapped=true, got %#v", msgs)
	}
}

func TestOnlineHotResumeSparseHistoryAndInFlight(t *testing.T) {
	if clientReadTimeout != 30*time.Second {
		t.Fatalf("expected tightened clientReadTimeout=30s, got %v", clientReadTimeout)
	}

	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 256), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()

	// 1. SERVER_HELLO advertises hot_resume_ok=true
	hub.HandleMessage(host, &IncomingMsg{Type: "HELLO", Proto: ProtocolVer})
	hello := drain(host)
	if len(hello) == 0 || hello[0]["t"] != "SERVER_HELLO" || hello[0]["hot_resume_ok"] != true {
		t.Fatalf("expected SERVER_HELLO with hot_resume_ok=true, got %#v", hello)
	}

	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "HotRoom",
		Room: json.RawMessage(`{"name":"HotRoom","level_idx":101}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	r := hub.rooms[code]
	hostToken := r.Seats[1].Token
	guestToken := r.Seats[2].Token

	hub.HandleMessage(host, &IncomingMsg{
		Type: "START_MATCH",
		Cfg:  json.RawMessage(`{"match_id":"hr1","level_idx":101,"seed":999,"turn_ticks":3,"input_delay_turns":2}`),
	})
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "hr1"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "hr1"})
	drain(host)
	drain(guest)

	// Run turns 2..201 with sparse commands (only 10, 196, 200 non-empty; 195, 197, 198, 199, 201 are empty no-ops!)
	for turn := 2; turn <= 201; turn++ {
		c1 := json.RawMessage(`[]`)
		c2 := json.RawMessage(`[]`)
		if turn == 10 {
			c1 = json.RawMessage(`[{"op":"early"}]`)
		} else if turn == 196 {
			c1 = json.RawMessage(`[{"op":"p1_196"}]`)
		} else if turn == 200 {
			c2 = json.RawMessage(`[{"op":"p2_200"}]`)
		}
		tid := turn
		hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &tid, Cmds: c1})
		hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &tid, Cmds: c2})
		if turn%40 == 0 {
			drain(host)
			drain(guest)
		}
	}
	drain(host)
	drain(guest)

	// Host also submits in-flight turns 202 and 203 before guest drops
	t202, t203 := 202, 203
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &t202, Cmds: json.RawMessage(`[{"op":"p1_202"}]`)})
	hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &t203, Cmds: json.RawMessage(`[{"op":"p1_203"}]`)})
	drain(host)
	drain(guest)

	// Guest drops unexpectedly -> server enters waiting_reconnect
	hub.UnregisterClient(guest)
	if r.Status != "waiting_reconnect" {
		t.Fatalf("expected waiting_reconnect after guest drop, got %s", r.Status)
	}
	drain(host)

	// 2. Guest hot-resumes from want_from_turn=195 and supplies its locally-buffered turn 202
	guest2 := mkClient()
	wantFrom := 195
	hub.HandleMessage(guest2, &IncomingMsg{
		Type:         "RECONNECT",
		Code:         code,
		Pid:          2,
		Token:        guestToken,
		HotResume:    true,
		MatchID:      "hr1",
		WantFromTurn: &wantFrom,
		MyTurns: []HotResumeTurn{
			{Turn: 202, Cmds: json.RawMessage(`[{"op":"p2_202"}]`)},
		},
	})
	gMsgs := drain(guest2)
	if len(gMsgs) < 2 || gMsgs[0]["t"] != "RECONNECT_STATE" || gMsgs[0]["hot_resume"] != true {
		t.Fatalf("expected compact hot-resume RECONNECT_STATE + PEER_RECONNECTED, got %#v", gMsgs)
	}
	rs := gMsgs[0]
	if rs["cfg"] != nil {
		t.Fatalf("hot-resume RECONNECT_STATE must omit heavy cfg/slot_snapshot")
	}
	if int(rs["want_from_turn"].(float64)) != 195 || int(rs["highest_complete_turn"].(float64)) != 202 {
		t.Fatalf("unexpected hot-resume range: want_from=%v highest=%v", rs["want_from_turn"], rs["highest_complete_turn"])
	}
	// Joint scan of r.History (>=195) must yield turns 196, 200, 202 (NOT turn 10!)
	turnsSlice := rs["turns"].([]any)
	if len(turnsSlice) != 3 {
		t.Fatalf("expected 3 sparse turns >=195 (196, 200, 202), got %d: %#v", len(turnsSlice), turnsSlice)
	}
	if int(turnsSlice[0].(map[string]any)["turn"].(float64)) != 196 ||
		int(turnsSlice[1].(map[string]any)["turn"].(float64)) != 200 ||
		int(turnsSlice[2].(map[string]any)["turn"].(float64)) != 202 {
		t.Fatalf("unexpected sparse hot-resume turns: %#v", turnsSlice)
	}
	// Joint scan of in-flight r.Turns (>=195) must yield turn 203 from P1
	extraSlice := rs["extra_turns"].([]any)
	if len(extraSlice) != 1 || int(extraSlice[0].(map[string]any)["turn"].(float64)) != 203 {
		t.Fatalf("expected 1 in-flight extra_turn (turn 203), got %#v", extraSlice)
	}
	if gMsgs[1]["t"] != "PEER_RECONNECTED" || gMsgs[1]["hot_resume"] != true {
		t.Fatalf("expected PEER_RECONNECTED(hot_resume=true) for guest2, got %#v", gMsgs[1])
	}
	// Host must receive relayed P2 turn 202 AND PEER_RECONNECTED(hot_resume=true)
	hMsgs := drain(host)
	var sawTurn202, sawPeerReconnected bool
	for _, m := range hMsgs {
		if m["t"] == "TURN" && int(m["turn"].(float64)) == 202 && int(m["pid"].(float64)) == 2 {
			sawTurn202 = true
		}
		if m["t"] == "PEER_RECONNECTED" && m["hot_resume"] == true {
			sawPeerReconnected = true
		}
	}
	if !sawTurn202 || !sawPeerReconnected || r.Status != "running" {
		t.Fatalf("host missing turn202 (%v) or PEER_RECONNECTED (%v), status=%s", sawTurn202, sawPeerReconnected, r.Status)
	}

	// 3. Mismatched match_id with hot_resume=true MUST gracefully degrade to full cold RECONNECT_STATE (with cfg)
	hub.UnregisterClient(guest2)
	drain(host)
	guest3 := mkClient()
	wf3 := 195
	hub.HandleMessage(guest3, &IncomingMsg{
		Type:         "RECONNECT",
		Code:         code,
		Pid:          2,
		Token:        guestToken,
		HotResume:    true,
		MatchID:      "stale_old_match",
		WantFromTurn: &wf3,
	})
	g3Msgs := drain(guest3)
	if len(g3Msgs) == 0 || g3Msgs[0]["t"] != "RECONNECT_STATE" || g3Msgs[0]["hot_resume"] == true || g3Msgs[0]["cfg"] == nil {
		t.Fatalf("expected cold RECONNECT_STATE fallback with cfg on match_id mismatch, got %#v", g3Msgs)
	}
	hub.HandleMessage(guest3, &IncomingMsg{Type: "RECONNECT_DONE", Pid: 2, Tick: 609, Hash: "AABBCCDD"})
	drain(host)
	drain(guest3)

	// 4. Both peers drop -> first peer waits (peer_ready=false), second peer resumes both!
	hub.UnregisterClient(host)
	hub.UnregisterClient(guest3)
	host2 := mkClient()
	wfBoth := 203
	hub.HandleMessage(host2, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 1, Token: hostToken,
		HotResume: true, MatchID: "hr1", WantFromTurn: &wfBoth,
	})
	h2Msgs := drain(host2)
	if len(h2Msgs) != 1 || h2Msgs[0]["t"] != "RECONNECT_STATE" || h2Msgs[0]["hot_resume"] != true || h2Msgs[0]["peer_ready"] != false {
		t.Fatalf("expected first reconnecting peer to receive hot RECONNECT_STATE with peer_ready=false only, got %#v", h2Msgs)
	}
	guest4 := mkClient()
	hub.HandleMessage(guest4, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken,
		HotResume: true, MatchID: "hr1", WantFromTurn: &wfBoth,
	})
	h2After := drain(host2)
	g4After := drain(guest4)
	if len(h2After) != 1 || h2After[0]["t"] != "PEER_RECONNECTED" || len(g4After) != 2 || g4After[1]["t"] != "PEER_RECONNECTED" {
		t.Fatalf("expected both peers to resume when second reconnects: h2=%#v g4=%#v", h2After, g4After)
	}

	// 5. HistoryCapped guard: once HistoryCapped is true, hot-resume is rejected cleanly BEFORE mutating
	//    seat.Client or deleting in-flight r.Turns (even when want_from_turn > HighestCompleteTurn).
	r.HistoryCapped = true
	r.HistoryCappedAtTurn = 150
	r.Turns[203] = &TurnBucket{Cmds: [3]json.RawMessage{nil, json.RawMessage(`[{"op":"build"}]`), nil}}
	hub.UnregisterClient(guest4)
	guest5 := mkClient()
	wfCapped := 200 // <= HighestCompleteTurn (202): truncated!
	hub.HandleMessage(guest5, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken,
		HotResume: true, MatchID: "hr1", WantFromTurn: &wfCapped,
	})
	if msgs := drain(guest5); len(msgs) == 0 || msgs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR when hot_resume want_from_turn <= HighestCompleteTurn under HistoryCapped, got %#v", msgs)
	}
	wfInFlightOnly := 203 // > HighestCompleteTurn (202), with MyTurns that would finalize turn 203!
	hub.HandleMessage(guest5, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken,
		HotResume: true, MatchID: "hr1", WantFromTurn: &wfInFlightOnly,
		MyTurns: []HotResumeTurn{{Turn: 203, Cmds: json.RawMessage(`[{"op":"move"}]`)}},
	})
	if msgs := drain(guest5); len(msgs) == 0 || msgs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR when HistoryCapped=true even for want_from_turn > HighestCompleteTurn, got %#v", msgs)
	}
	if r.Seats[2].Client != nil || r.Seats[2].Connected || guest5.roomCode != "" || guest5.pid != 0 {
		t.Fatalf("expected seat & client to remain detached after HistoryCapped rejection")
	}
	if r.Turns[203] == nil || r.HighestCompleteTurn != 202 {
		t.Fatalf("expected in-flight turn 203 preserved when HistoryCapped hot-resume rejected (hct=%d)", r.HighestCompleteTurn)
	}

	// 6. Cap tripped mid-MyTurns ingestion: seat & client MUST be cleanly detached before returning ERROR.
	r.HistoryCapped = false
	r.HistoryCappedAtTurn = -1
	r.HistoryBytes = maxRoomHistoryBytes - 10
	guest6 := mkClient()
	wfMidCap := 203
	hub.HandleMessage(guest6, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken,
		HotResume: true, MatchID: "hr1", WantFromTurn: &wfMidCap,
		MyTurns: []HotResumeTurn{{Turn: 203, Cmds: json.RawMessage(`[{"op":"move","pad":"0123456789abcdef"}]`)}},
	})
	if msgs := drain(guest6); len(msgs) == 0 || msgs[0]["t"] != "ERROR" {
		t.Fatalf("expected ERROR when MyTurns trips HistoryCapped mid-hot-resume, got %#v", msgs)
	}
	if r.Seats[2].Client != nil || r.Seats[2].Connected || guest6.roomCode != "" || guest6.pid != 0 || r.Status != "waiting_reconnect" {
		t.Fatalf("expected seat & client cleanly detached (waiting_reconnect) when MyTurns trips HistoryCapped mid-hot-resume, status=%s", r.Status)
	}
}

func TestGuestLevelModePatchAndMatchFlowRelay(t *testing.T) {
	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 64), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()
	hub.HandleMessage(host, &IncomingMsg{
		Type: "CREATE_ROOM",
		Name: "ModeRoom",
		Room: json.RawMessage(`{"name":"ModeRoom","level_idx":101,"level_mode":1,"level_difficulty":2}`),
	})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	drain(host)
	drain(guest)

	// 1. Guest SET_GUEST room_patch.level_mode=2 (Heroic) updates RoomJSON & broadcasts ROOM_STATE
	hub.HandleMessage(guest, &IncomingMsg{
		Type:      "SET_GUEST",
		RoomPatch: json.RawMessage(`{"level_mode":2}`),
	})
	r := hub.rooms[code]
	var rm map[string]any
	if err := json.Unmarshal(r.RoomJSON, &rm); err != nil {
		t.Fatalf("unmarshal RoomJSON failed: %v", err)
	}
	if int(rm["level_mode"].(float64)) != 2 || r.Meta.LevelMode != 2 {
		t.Fatalf("expected level_mode=2 after guest room_patch, got rm=%#v meta=%#v", rm, r.Meta)
	}
	gMsgs := drain(guest)
	if len(gMsgs) == 0 || gMsgs[0]["t"] != "ROOM_STATE" {
		t.Fatalf("expected ROOM_STATE broadcast to guest, got %#v", gMsgs)
	}
	drain(host)

	// 2. Out-of-range level_mode (0 / 4) in room_patch MUST be rejected while keeping valid value 2
	hub.HandleMessage(guest, &IncomingMsg{
		Type:      "SET_GUEST",
		RoomPatch: json.RawMessage(`{"level_mode":4}`),
	})
	_ = json.Unmarshal(r.RoomJSON, &rm)
	if int(rm["level_mode"].(float64)) != 2 {
		t.Fatalf("invalid level_mode=4 should be rejected, got %#v", rm["level_mode"])
	}
	drain(host)
	drain(guest)

	// 3. START_MATCH cfg.level_mode=3 (Iron) syncs RoomJSON["level_mode"] and r.Meta.LevelMode
	hub.HandleMessage(host, &IncomingMsg{
		Type: "START_MATCH",
		Cfg:  json.RawMessage(`{"match_id":"lm1","level_idx":251,"level_mode":3,"seed":42,"turn_ticks":3,"input_delay_turns":2}`),
	})
	_ = json.Unmarshal(r.RoomJSON, &rm)
	if int(rm["level_idx"].(float64)) != 251 || int(rm["level_mode"].(float64)) != 3 || r.Meta.LevelMode != 3 {
		t.Fatalf("expected START_MATCH to sync level_idx=251 level_mode=3, got rm=%#v meta=%#v", rm, r.Meta)
	}
	drain(host)
	drain(guest)

	// 4. MATCH_FLOW relays valid level_mode (1..3) to peer and omits invalid values
	lvNext, modeBlitz := 252, 2
	hub.HandleMessage(guest, &IncomingMsg{
		Type:      "MATCH_FLOW",
		Action:    "next",
		LevelIdx:  &lvNext,
		LevelMode: &modeBlitz,
	})
	hMsgs := drain(host)
	if len(hMsgs) != 1 || hMsgs[0]["t"] != "MATCH_FLOW" || int(hMsgs[0]["level_idx"].(float64)) != 252 || int(hMsgs[0]["level_mode"].(float64)) != 2 {
		t.Fatalf("expected MATCH_FLOW with level_idx=252 level_mode=2 relayed to host, got %#v", hMsgs)
	}

	badMode := 9
	hub.HandleMessage(guest, &IncomingMsg{
		Type:      "MATCH_FLOW",
		Action:    "restart",
		LevelIdx:  &lvNext,
		LevelMode: &badMode,
	})
	hMsgs2 := drain(host)
	if len(hMsgs2) != 1 || hMsgs2[0]["t"] != "MATCH_FLOW" {
		t.Fatalf("expected MATCH_FLOW restart relayed, got %#v", hMsgs2)
	}
	if _, exists := hMsgs2[0]["level_mode"]; exists {
		t.Fatalf("invalid level_mode=9 must not be relayed in MATCH_FLOW, got %#v", hMsgs2[0])
	}
}

type recordingConn struct {
	net.Conn
	mu     sync.Mutex
	writes [][]byte
}

func (rc *recordingConn) Write(p []byte) (int, error) {
	cp := make([]byte, len(p))
	copy(cp, p)
	rc.mu.Lock()
	rc.writes = append(rc.writes, cp)
	rc.mu.Unlock()
	return rc.Conn.Write(p)
}

func TestWriteLoopCoalescing16KB(t *testing.T) {
	srvConn, cliConn := net.Pipe()
	defer srvConn.Close()
	defer cliConn.Close()

	rec := &recordingConn{Conn: srvConn}
	c := &Client{
		conn:   rec,
		sendCh: make(chan outboundFrame, 64),
		done:   make(chan struct{}),
	}

	// Pre-fill 12 short frames (~40B each) plus 2 medium frames (~10KB each) to verify both coalescing and 16KB split
	var expected bytes.Buffer
	for i := 0; i < 12; i++ {
		line := []byte(`{"t":"TURN","turn":1,"pid":1,"cmds":[]}` + "\n")
		expected.Write(line)
		c.sendCh <- outboundFrame{raw: line}
	}
	med := []byte(`{"t":"PAD","d":"` + strings.Repeat("A", 10*1024) + `"}` + "\n")
	expected.Write(med)
	c.sendCh <- outboundFrame{raw: med}
	expected.Write(med)
	c.sendCh <- outboundFrame{raw: med}

	readDone := make(chan []byte, 1)
	go func() {
		buf := make([]byte, expected.Len())
		n := 0
		for n < len(buf) {
			k, err := cliConn.Read(buf[n:])
			n += k
			if err != nil {
				break
			}
		}
		readDone <- buf[:n]
	}()

	go c.writeLoop()
	got := <-readDone
	c.Close()

	if !bytes.Equal(got, expected.Bytes()) {
		t.Fatalf("coalesced byte stream mismatch: got %d bytes, want %d bytes", len(got), expected.Len())
	}
	rec.mu.Lock()
	numWrites := len(rec.writes)
	var maxSingle int
	for _, w := range rec.writes {
		if len(w) > maxSingle {
			maxSingle = len(w)
		}
	}
	rec.mu.Unlock()
	if numWrites >= 14 {
		t.Fatalf("expected 14 queued frames to coalesce into far fewer Write syscalls, got %d writes", numWrites)
	}
	if maxSingle > maxWriteCoalesce {
		t.Fatalf("coalesced Write exceeded 16KB cap: %d > %d", maxSingle, maxWriteCoalesce)
	}
}

func TestPreHelloIdleConnectionTimeoutKick(t *testing.T) {
	if defaultPreHelloTimeout != 10*time.Second {
		t.Fatalf("expected defaultPreHelloTimeout=10s, got %v", defaultPreHelloTimeout)
	}

	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	hub.preHelloTimeout = 120 * time.Millisecond

	// Case 1: Idle socket that never sends HELLO must be kicked after preHelloTimeout
	srvConn1, cliConn1 := net.Pipe()
	defer cliConn1.Close()
	c1 := NewClient(srvConn1, hub)
	hub.TryRegisterClient(c1)

	done1 := make(chan struct{})
	go func() {
		c1.readLoop()
		close(done1)
	}()

	select {
	case <-done1:
	case <-time.After(1500 * time.Millisecond):
		t.Fatalf("idle pre-HELLO connection was not kicked within timeout")
	}
	if hub.metricPreHelloTimeouts.Load() != 1 {
		t.Fatalf("expected metricPreHelloTimeouts=1, got %d", hub.metricPreHelloTimeouts.Load())
	}
	if hub.metricActiveConns.Load() != 0 {
		t.Fatalf("expected active_conns=0 after pre-HELLO kick, got %d", hub.metricActiveConns.Load())
	}

	// Case 2: Client that completes HELLO survives well past preHelloTimeout
	srvConn2, cliConn2 := net.Pipe()
	defer cliConn2.Close()
	c2 := NewClient(srvConn2, hub)
	hub.TryRegisterClient(c2)

	done2 := make(chan struct{})
	go c2.writeLoop()
	go func() {
		c2.readLoop()
		close(done2)
	}()

	_, err := cliConn2.Write([]byte(`{"t":"HELLO","proto":3,"name":"GoodPeer"}` + "\n"))
	if err != nil {
		t.Fatalf("write HELLO failed: %v", err)
	}
	_ = cliConn2.SetReadDeadline(time.Now().Add(time.Second))
	br := bufio.NewReader(cliConn2)
	resp, err := br.ReadString('\n')
	if err != nil || !strings.Contains(resp, "SERVER_HELLO") {
		t.Fatalf("expected SERVER_HELLO response, got %q err=%v", resp, err)
	}

	select {
	case <-done2:
		t.Fatalf("authenticated client should not be kicked after preHelloTimeout")
	case <-time.After(220 * time.Millisecond):
	}
	if !c2.helloDone.Load() {
		t.Fatalf("expected c2.helloDone=true after HELLO")
	}
	c2.Close()
	<-done2
}

func TestPrivateRoomPasswordBruteForceLockout(t *testing.T) {
	if pwMaxFailures != 5 || defaultPwLockDuration != 60*time.Second {
		t.Fatalf("expected pwMaxFailures=5 and defaultPwLockDuration=60s, got %d / %v", pwMaxFailures, defaultPwLockDuration)
	}

	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	hub.pwLockDuration = 180 * time.Millisecond

	mkClient := func(ip string) *Client {
		c := &Client{remoteIP: ip, hub: hub, sendCh: make(chan outboundFrame, 32), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient("127.0.0.1")
	pub := false
	hub.HandleMessage(host, &IncomingMsg{
		Type:     "CREATE_ROOM",
		Name:     "SecretRoom",
		Password: "kr2026",
		Public:   &pub,
		Room:     json.RawMessage(`{"name":"SecretRoom","level_idx":101}`),
	})
	code := host.roomCode
	drain(host)

	attacker1 := mkClient("203.0.113.88")
	for i := 1; i <= 4; i++ {
		hub.HandleMessage(attacker1, &IncomingMsg{Type: "JOIN_ROOM", Code: code, Password: "wrong"})
		msgs := drain(attacker1)
		if len(msgs) != 1 || msgs[0]["t"] != "ERROR" || msgs[0]["msg"] != "Incorrect room password!" {
			t.Fatalf("attempt %d expected standard wrong-password error, got %#v", i, msgs)
		}
	}
	if hub.metricPwLockRejects.Load() != 0 {
		t.Fatalf("should not lock before 5th failure, got pw_lock_rejects=%d", hub.metricPwLockRejects.Load())
	}

	// 5th consecutive wrong password triggers lockout
	hub.HandleMessage(attacker1, &IncomingMsg{Type: "JOIN_ROOM", Code: code, Password: "wrong"})
	msgs5 := drain(attacker1)
	if len(msgs5) != 1 || msgs5[0]["t"] != "ERROR" || !strings.Contains(msgs5[0]["msg"].(string), "锁定") {
		t.Fatalf("5th failure expected lockout ERROR, got %#v", msgs5)
	}
	if hub.metricPwLockRejects.Load() != 1 {
		t.Fatalf("expected pw_lock_rejects=1 on 5th failure, got %d", hub.metricPwLockRejects.Load())
	}

	// Even a brand-new connection from the SAME IP with the CORRECT password is rejected while locked
	attacker2 := mkClient("203.0.113.88")
	hub.HandleMessage(attacker2, &IncomingMsg{Type: "JOIN_ROOM", Code: code, Password: "kr2026"})
	if attacker2.roomCode != "" {
		t.Fatalf("locked IP must be rejected even with correct password")
	}
	msgs6 := drain(attacker2)
	if len(msgs6) != 1 || msgs6[0]["t"] != "ERROR" || !strings.Contains(msgs6[0]["msg"].(string), "密码错误次数过多") {
		t.Fatalf("expected active lockout error, got %#v", msgs6)
	}
	if hub.metricPwLockRejects.Load() != 2 {
		t.Fatalf("expected pw_lock_rejects=2 during lockout, got %d", hub.metricPwLockRejects.Load())
	}

	// Innocent player from a different IP can still join cleanly
	goodGuest := mkClient("198.51.100.77")
	hub.HandleMessage(goodGuest, &IncomingMsg{Type: "JOIN_ROOM", Code: code, Password: "kr2026"})
	if goodGuest.roomCode != code {
		t.Fatalf("different IP should not be affected by attacker IP lockout")
	}
	hub.HandleMessage(goodGuest, &IncomingMsg{Type: "LEAVE_ROOM"})
	drain(host)

	// After lockout duration expires, original IP can join cleanly with correct password
	time.Sleep(210 * time.Millisecond)
	hub.HandleMessage(attacker2, &IncomingMsg{Type: "JOIN_ROOM", Code: code, Password: "kr2026"})
	if attacker2.roomCode != code {
		t.Fatalf("IP should be able to join with correct password after lockout expires")
	}
}

func TestHealthGoldenSignalsHTTPTimeoutsAndGracefulBroadcast(t *testing.T) {
	hub := NewHubWithLimits(20, 100, 10, 4, 60*time.Second)
	srv := newHTTPServer("127.0.0.1:0", hub, nil)
	if srv.ReadHeaderTimeout != 5*time.Second {
		t.Fatalf("expected ReadHeaderTimeout=5s, got %v", srv.ReadHeaderTimeout)
	}
	if srv.WriteTimeout != 15*time.Second {
		t.Fatalf("expected WriteTimeout=15s, got %v", srv.WriteTimeout)
	}
	if srv.IdleTimeout != 60*time.Second {
		t.Fatalf("expected IdleTimeout=60s, got %v", srv.IdleTimeout)
	}

	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 64), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) {
		for {
			select {
			case <-c.sendCh:
			default:
				return
			}
		}
	}

	host := mkClient()
	guest := mkClient()
	hub.HandleMessage(host, &IncomingMsg{Type: "CREATE_ROOM", Name: "MetricsRoom", Room: json.RawMessage(`{"name":"MetricsRoom","level_idx":101}`)})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	r := hub.rooms[code]
	guestToken := r.Seats[2].Token
	hub.HandleMessage(host, &IncomingMsg{
		Type: "START_MATCH",
		Cfg:  json.RawMessage(`{"match_id":"met1","level_idx":101,"seed":42,"turn_ticks":3,"input_delay_turns":2}`),
	})
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "met1"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "met1"})
	drain(host)
	drain(guest)

	// Relay 5 turns (10 peer relays total)
	for turn := 2; turn <= 6; turn++ {
		tid := turn
		hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &tid, Cmds: json.RawMessage(`[]`)})
		hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &tid, Cmds: json.RawMessage(`[]`)})
	}
	drain(host)
	drain(guest)

	// Trigger 1 hot resume
	hub.UnregisterClient(guest)
	guestHot := mkClient()
	wf := 5
	hub.HandleMessage(guestHot, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken,
		HotResume: true, MatchID: "met1", WantFromTurn: &wf,
	})
	drain(host)
	drain(guestHot)

	// Trigger 1 cold reconnect
	hub.UnregisterClient(guestHot)
	guestCold := mkClient()
	hub.HandleMessage(guestCold, &IncomingMsg{
		Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken,
	})
	drain(host)
	drain(guestCold)

	// Query real HTTP /health handler and verify all atomic Golden Signals
	req := httptest.NewRequest(http.MethodGet, "/health", nil)
	rec := httptest.NewRecorder()
	srv.Handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200 on /health, got %d", rec.Code)
	}
	var stats map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &stats); err != nil {
		t.Fatalf("failed to decode /health JSON: %v", err)
	}

	assertInt := func(key string, minVal int64, exact bool) {
		v, ok := stats[key].(float64)
		if !ok {
			t.Fatalf("/health missing numeric key %q: %#v", key, stats)
		}
		got := int64(v)
		if exact && got != minVal {
			t.Fatalf("/health %q: got %d, want %d", key, got, minVal)
		}
		if !exact && got < minVal {
			t.Fatalf("/health %q: got %d, want >= %d", key, got, minVal)
		}
	}
	assertInt("active_rooms", 1, true)
	assertInt("active_conns", 2, true)
	assertInt("turns_relayed", 10, true)
	assertInt("hot_resumes", 1, true)
	assertInt("cold_reconnects", 1, true)
	assertInt("uptime_sec", 0, false)
	assertInt("goroutines", 1, false)

	// Graceful shutdown broadcast delivers ERROR notice to connected clients
	notified := hub.BroadcastShutdown("maintenance")
	if len(notified) != 2 {
		t.Fatalf("expected BroadcastShutdown to notify 2 active clients, got %d", len(notified))
	}
	select {
	case f := <-host.sendCh:
		raw, _ := f.encode()
		if !strings.Contains(string(raw), "maintenance") {
			t.Fatalf("expected shutdown notice in host sendCh, got %s", string(raw))
		}
	default:
		t.Fatalf("expected shutdown notice queued for host")
	}
}

func TestReconnectStateFIFOBeforeConcurrentTurns(t *testing.T) {
	hub := NewHubWithLimits(10, 50, 10, 4, 60*time.Second)
	mkClient := func() *Client {
		c := &Client{remoteIP: "127.0.0.1", hub: hub, sendCh: make(chan outboundFrame, 256), done: make(chan struct{})}
		hub.TryRegisterClient(c)
		return c
	}
	drain := func(c *Client) []map[string]any {
		var out []map[string]any
		for {
			select {
			case f := <-c.sendCh:
				b, _ := f.encode()
				var m map[string]any
				_ = json.Unmarshal(b, &m)
				out = append(out, m)
			default:
				return out
			}
		}
	}

	host := mkClient()
	guest := mkClient()
	hub.HandleMessage(host, &IncomingMsg{Type: "CREATE_ROOM", Name: "FifoRoom", Room: json.RawMessage(`{"name":"FifoRoom","level_idx":101}`)})
	code := host.roomCode
	hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: code})
	r := hub.rooms[code]
	guestToken := r.Seats[2].Token

	// Build a heavy ~250KB MatchCfgRaw + sparse history so encoding RECONNECT_STATE takes far longer than a tiny TURN
	heavyCfg := json.RawMessage(`{"match_id":"fifo1","level_idx":101,"seed":123,"turn_ticks":3,"input_delay_turns":2,"pad":"` + strings.Repeat("X", 250*1024) + `"}`)
	hub.HandleMessage(host, &IncomingMsg{Type: "START_MATCH", Cfg: heavyCfg})
	hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "fifo1"})
	hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "fifo1"})
	for turn := 2; turn <= 40; turn++ {
		tid := turn
		hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &tid, Cmds: json.RawMessage(`[{"op":"b"}]`)})
		hub.HandleMessage(guest, &IncomingMsg{Type: "TURN", Pid: 2, Turn: &tid, Cmds: json.RawMessage(`[]`)})
	}
	drain(host)
	drain(guest)

	// Hammer 25 cold reconnects while P1 concurrently spams TURN frames across goroutines:
	// RECONNECT_STATE MUST ALWAYS be index 0 in guest2.sendCh (never reordered behind a concurrent TURN!).
	for iter := 0; iter < 25; iter++ {
		hub.UnregisterClient(guest)
		drain(host)

		guest2 := mkClient()
		start := make(chan struct{})
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			<-start
			hub.HandleMessage(guest2, &IncomingMsg{Type: "RECONNECT", Code: code, Pid: 2, Token: guestToken})
		}()
		go func(baseTurn int) {
			defer wg.Done()
			<-start
			for k := 0; k < 5; k++ {
				tid := baseTurn + k
				hub.HandleMessage(host, &IncomingMsg{Type: "TURN", Pid: 1, Turn: &tid, Cmds: json.RawMessage(`[]`)})
			}
		}(41 + iter*5)
		close(start)
		wg.Wait()

		msgs := drain(guest2)
		if len(msgs) == 0 || msgs[0]["t"] != "RECONNECT_STATE" {
			t.Fatalf("iter %d: FIFO violation! expected msgs[0]==RECONNECT_STATE, got %#v", iter, msgs)
		}
		guest = guest2
		drain(host)
	}
}
