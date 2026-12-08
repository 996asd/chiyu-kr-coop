package main

import (
	"encoding/json"
	"fmt"
	"log"
	"math"
	"strings"
	"time"
)

func (h *Hub) HandleMessage(c *Client, msg *IncomingMsg) {
	// PING/PONG doesn't even need the Hub lock!
	if msg.Type == "PING" {
		c.Send(map[string]any{"t": "PONG", "ts": msg.Ts})
		return
	}
	// BUG_REPORT persists JSON to disk under ReportStore's own lock so it NEVER stalls 60Hz match relay!
	if msg.Type == "BUG_REPORT" {
		h.handleBugReport(c, msg)
		return
	}

	var out outbox
	h.mu.Lock()
	switch msg.Type {
	case "HELLO":
		h.onHelloLocked(c, msg, &out)
	case "LIST_ROOMS":
		out.send(c, map[string]any{"t": "ROOM_LIST", "rooms": h.buildRoomListLocked()})
	case "CREATE_ROOM":
		h.onCreateRoomLocked(c, msg, &out)
	case "JOIN_ROOM":
		h.onJoinRoomLocked(c, msg, &out)
	case "LEAVE_ROOM":
		h.handleDisconnectLocked(c, true, &out)
	case "UPDATE_ROOM":
		h.onUpdateRoomLocked(c, msg, &out)
	case "SET_GUEST":
		h.onSetGuestLocked(c, msg, &out)
	case "START_MATCH":
		h.onStartMatchLocked(c, msg, &out)
	case "LOAD_DONE":
		h.onLoadDoneLocked(c, msg, &out)
	case "TURN":
		h.onTurnLocked(c, msg, &out)
	case "SYNC_RESUME":
		h.onSyncResumeLocked(c, msg, &out)
	case "SYNC_SPEED":
		h.onSyncSpeedLocked(c, msg, &out)
	case "RECONNECT":
		h.onReconnectLocked(c, msg, &out)
	case "RECONNECT_DONE":
		h.onReconnectDoneLocked(c, msg, &out)
	case "VOICE":
		h.onVoiceLocked(c, msg, &out)
	case "CHAT":
		h.onChatLocked(c, msg, &out)
	case "DESYNC_DIAG":
		h.onDesyncDiagLocked(c, msg, &out)
	case "RETURN_LOBBY":
		h.onReturnLobbyLocked(c, msg, &out)
	case "MATCH_FLOW":
		h.onMatchFlowLocked(c, msg, &out)
	default:
		out.send(c, map[string]any{"t": "ERROR", "msg": "Unknown message type: " + msg.Type})
	}
	h.mu.Unlock()
	out.flush()
}

func (h *Hub) handleBugReport(c *Client, msg *IncomingMsg) {
	h.mu.Lock()
	rs := h.reports
	h.mu.Unlock()
	if rs == nil || !rs.Enabled() {
		c.Send(map[string]any{
			"t":   "BUG_REPORT_ERR",
			"msg": "当前公网中继服未开启云端报错收集，请改用「本地导出 (.json)」把文件发给作者。",
		})
		return
	}
	sum, err := rs.Save(c.remoteIP, msg.Note, msg.Report)
	if err != nil {
		log.Printf("[REPORT] Rejected upload from client %d (%s): %v", c.id, c.remoteIP, err)
		c.Send(map[string]any{
			"t":   "BUG_REPORT_ERR",
			"msg": err.Error(),
		})
		return
	}
	log.Printf("[REPORT] Saved #%s (%d bytes, level=%d, reason=%s, crash=%v, desync=%d) from %s",
		sum.Code, sum.Bytes, sum.LevelIdx, sum.Reason, sum.HasCrash, sum.DesyncTick, c.remoteIP)
	c.Send(map[string]any{
		"t":           "BUG_REPORT_OK",
		"code":        sum.Code,
		"bytes":       sum.Bytes,
		"received_at": sum.ReceivedAt,
	})
}

func (h *Hub) onReturnLobbyLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode == "" || c.pid < 1 || c.pid > 2 {
		return
	}
	r, ok := h.rooms[c.roomCode]
	if !ok {
		return
	}
	r.Status = "lobby"
	r.MatchID = ""
	r.MatchCfgRaw = nil
	r.Turns = nil
	r.History = nil
	r.HistoryBytes = 0
	r.HistoryCapped = false
	r.HistoryCappedAtTurn = -1
	r.HighestCompleteTurn = 0
	r.Paused = false
	r.GameSpeed = 1
	r.UpdatedAt = time.Now()
	for pid := 1; pid <= 2; pid++ {
		if r.Seats[pid] != nil {
			r.Seats[pid].Loaded = false
			r.Seats[pid].CatchingUp = false
			r.Seats[pid].LastSentTurn = 0
			r.Seats[pid].Ready = true
		}
	}
	log.Printf("[ROOM %s] P%d triggered RETURN_LOBBY -> keeping TCP alive back in war table", r.Code, c.pid)
	p1Conn := r.Seats[1] != nil && r.Seats[1].Connected
	p2Conn := r.Seats[2] != nil && r.Seats[2].Connected
	p2Ready := p2Conn && r.Seats[2].Ready
	for pid := 1; pid <= 2; pid++ {
		if r.Seats[pid] != nil && r.Seats[pid].Connected && r.Seats[pid].Client != nil {
			otherConn := p2Conn
			otherReady := p2Ready
			if pid == 2 {
				otherConn = p1Conn
				otherReady = p1Conn
			}
			out.send(r.Seats[pid].Client, map[string]any{
				"t":              "RETURN_LOBBY",
				"pid":            c.pid,
				"room":           r.RoomJSON,
				"peer_connected": otherConn,
				"peer_ready":     otherReady,
			})
		}
	}
}


func (h *Hub) onHelloLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if msg.Proto != ProtocolVer {
		out.send(c, map[string]any{
			"t":   "ERROR",
			"msg": fmt.Sprintf("Protocol mismatch! Server=%d Client=%d. Please update KR-MP MOD.", ProtocolVer, msg.Proto),
		})
		return
	}
	c.helloDone.Store(true)
	c.modVer = sanitizeLabel(msg.ModVer, 32, "")
	h.setClientOSLocked(c, msg.OS)
	c.flVer = msg.FLVer
	c.scriptHash = msg.ScriptHash
	c.tickLen = msg.TickLen
	if msg.Name != "" {
		c.name = sanitizeLabel(msg.Name, 24, fmt.Sprintf("Player-%d", c.id))
	} else if msg.PlayerName != "" {
		c.name = sanitizeLabel(msg.PlayerName, 24, fmt.Sprintf("Player-%d", c.id))
	} else if c.name == "" {
		c.name = fmt.Sprintf("Player-%d", c.id)
	}

	out.send(c, map[string]any{
		"t":                  "SERVER_HELLO",
		"server_ver":         ServerVersion,
		"proto":              ProtocolVer,
		"voice_ok":           true,
		"chat_ok":            true,
		"guest_stage_ok":     true,
		"guest_patch_ok":     true,
		"lobby_reconnect_ok": true,
		"hot_resume_ok":      true,
		"direct_next_ok":     true,
		"stats_flow_ok":      true,
		"report_ok":          h.ReportsEnabled(),
		"client_id":          c.id,
		"rooms":              h.buildRoomListLocked(),
	})
}

func (h *Hub) generateUniqueCodeLocked() string {
	for i := 0; i < 64; i++ {
		code := randomCode(4)
		if _, exists := h.rooms[code]; !exists {
			return code
		}
	}
	return randomCode(6)
}

func parseRoomMeta(raw json.RawMessage) RoomMeta {
	meta := RoomMeta{
		Name:            "KR-MP Online Room",
		LevelIdx:        101,
		LevelMode:       1,
		LevelDifficulty: 2,
		EconMode:        "independent",
		TowerMode:       "owned",
		Heroes:          []int{48, 49},
	}
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &meta)
	}
	return meta
}

func (h *Hub) onCreateRoomLocked(c *Client, msg *IncomingMsg, out *outbox) {
	now := time.Now()
	if !c.lastCreateRoom.IsZero() && now.Sub(c.lastCreateRoom) < 2*time.Second {
		out.send(c, map[string]any{"t": "ERROR", "msg": "创建房间过于频繁，请 2 秒后再试。"})
		return
	}
	if c.roomCode != "" {
		h.handleDisconnectLocked(c, true, out)
	}
	if len(h.rooms) >= h.maxRooms {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Server room limit reached; try again shortly."})
		return
	}
	if c.remoteIP != "" && !isLoopbackIP(c.remoteIP) {
		ipRooms := 0
		for _, r := range h.rooms {
			if r.HostIP == c.remoteIP {
				ipRooms++
			}
		}
		if ipRooms >= h.maxRoomsPerIP {
			out.send(c, map[string]any{"t": "ERROR", "msg": "同一 IP 创建房间数量已达上限，请先关闭旧房间。"})
			return
		}
	}

	flVer := msg.FLVer
	if flVer == "" {
		flVer = c.flVer
	}
	modVer := sanitizeLabel(msg.ModVer, 32, "")
	if modVer == "" {
		modVer = c.modVer
	} else {
		c.modVer = modVer
	}
	hostOS := h.setClientOSLocked(c, msg.OS)
	if hostOS == "" {
		hostOS = h.getClientOSLocked(c)
	}
	scriptHash := msg.ScriptHash
	if scriptHash == "" {
		scriptHash = c.scriptHash
	}
	tickLen := msg.TickLen
	if tickLen <= 0 {
		tickLen = c.tickLen
	}
	if tickLen <= 0 {
		tickLen = 1.0 / 60.0
	}

	hostName := msg.PlayerName
	if hostName == "" {
		hostName = c.name
	}
	hostName = sanitizeLabel(hostName, 24, "Player 1")
	c.name = hostName

	public := true
	if msg.Public != nil {
		public = *msg.Public
	}

	if len(msg.Room) > maxRoomJSONBytes {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Room config exceeds 64 KB limit."})
		return
	}

	meta := parseRoomMeta(msg.Room)
	rawRoomName := strings.TrimSpace(msg.Name)
	if rawRoomName == "" {
		rawRoomName = meta.Name
	}
	roomName := sanitizeLabel(rawRoomName, 32, "KR-MP Co-op")

	roomJSON := msg.Room
	if len(roomJSON) == 0 {
		roomJSON, _ = json.Marshal(meta)
	}

	code := h.generateUniqueCodeLocked()
	token := randomToken()
	c.lastCreateRoom = now

	r := &Room{
		Code:       code,
		Name:       roomName,
		HostIP:     c.remoteIP,
		Password:   msg.Password,
		Public:     public,
		Status:     "lobby",
		CreatedAt:  now,
		UpdatedAt:  now,
		ModVer:     modVer,
		HostOS:     hostOS,
		FLVer:      flVer,
		ScriptHash: scriptHash,
		TickLen:    tickLen,
		RoomJSON:   append(json.RawMessage(nil), roomJSON...),
		Meta:       meta,
		GameSpeed:  1,
	}
	r.Seats[1] = &Seat{
		Pid:       1,
		Name:      hostName,
		ModVer:    modVer,
		OS:        hostOS,
		Token:     token,
		Client:    c,
		Connected: true,
		Ready:     true,
	}

	h.addRoomLocked(r)
	c.roomCode = code
	c.pid = 1

	log.Printf("[ROOM %s] Created by %s (public=%v pw=%v FL=%s hash=%s)",
		code, hostName, public, r.Password != "", r.FLVer, r.ScriptHash)

	out.send(c, map[string]any{
		"t":         "ROOM_CREATED",
		"code":      code,
		"pid":       1,
		"token":     token,
		"room":      r.RoomJSON,
		"host_name": hostName,
		"public":    public,
		"has_pw":    r.Password != "",
	})
}

func (h *Hub) onJoinRoomLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode != "" {
		h.handleDisconnectLocked(c, true, out)
	}
	code := strings.ToUpper(strings.TrimSpace(msg.Code))
	r, ok := h.rooms[code]
	if !ok {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Room not found: " + code})
		return
	}
	if r.Status != "lobby" {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Match already in progress! Use RECONNECT if you dropped."})
		return
	}
	if r.Seats[2] != nil && r.Seats[2].Connected {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Room is full (2/2)!"})
		return
	}
	if r.Password != "" {
		now := time.Now()
		pwKey := c.remoteIP
		if pwKey == "" {
			pwKey = fmt.Sprintf("cid:%d", c.id)
		}
		if rec, exists := h.pwFails[pwKey]; exists && now.Before(rec.lockedUntil) {
			remain := int(math.Ceil(rec.lockedUntil.Sub(now).Seconds()))
			if remain < 1 {
				remain = 1
			}
			h.metricPwLockRejects.Add(1)
			out.send(c, map[string]any{
				"t":   "ERROR",
				"msg": fmt.Sprintf("密码错误次数过多，请 %d 秒后再试。", remain),
			})
			return
		}
		if msg.Password != r.Password {
			rec := h.pwFails[pwKey]
			if rec == nil || (!rec.lockedUntil.IsZero() && !now.Before(rec.lockedUntil)) {
				rec = &pwFailRecord{}
				h.pwFails[pwKey] = rec
			}
			rec.fails++
			rec.lastAttempt = now
			if rec.fails >= pwMaxFailures {
				lockDur := h.getPwLockDuration()
				rec.lockedUntil = now.Add(lockDur)
				h.metricPwLockRejects.Add(1)
				lockSec := int(math.Ceil(lockDur.Seconds()))
				if lockSec < 1 {
					lockSec = 1
				}
				log.Printf("[LIMIT] Private room password brute-force lock for %s (%d fails -> %v)", pwKey, rec.fails, lockDur)
				out.send(c, map[string]any{
					"t":   "ERROR",
					"msg": fmt.Sprintf("连续输错 %d 次密码，已锁定 %d 秒后再试。", pwMaxFailures, lockSec),
				})
				return
			}
			out.send(c, map[string]any{"t": "ERROR", "msg": "Incorrect room password!"})
			return
		}
		delete(h.pwFails, pwKey)
	}

	// Enforce version & core script hash integrity check before allowing join
	flVer := msg.FLVer
	if flVer == "" {
		flVer = c.flVer
	}
	modVer := sanitizeLabel(msg.ModVer, 32, "")
	if modVer == "" {
		modVer = c.modVer
	} else {
		c.modVer = modVer
	}
	guestOS := h.setClientOSLocked(c, msg.OS)
	if guestOS == "" {
		guestOS = h.getClientOSLocked(c)
	}
	scriptHash := msg.ScriptHash
	if scriptHash == "" {
		scriptHash = c.scriptHash
	}
	tickLen := msg.TickLen
	if tickLen <= 0 {
		tickLen = c.tickLen
	}

	if r.FLVer != "" && flVer != "" && r.FLVer != flVer {
		out.send(c, map[string]any{
			"t":   "ERROR",
			"msg": fmt.Sprintf("FL version mismatch! Room=%s Yours=%s", r.FLVer, flVer),
		})
		return
	}
	if r.ModVer != "" && modVer != "" && r.ModVer != modVer {
		out.send(c, map[string]any{
			"t":   "ERROR",
			"msg": fmt.Sprintf("MOD version mismatch! Room=%s Yours=%s", r.ModVer, modVer),
		})
		return
	}
	if r.ScriptHash != "" && scriptHash != "" && r.ScriptHash != scriptHash {
		out.send(c, map[string]any{
			"t":   "ERROR",
			"msg": fmt.Sprintf("FL core script hash mismatch! Room=%s Yours=%s (files differ!)", r.ScriptHash, scriptHash),
		})
		return
	}
	if tickLen > 0 && math.Abs(tickLen-r.TickLen) > 1e-4 {
		out.send(c, map[string]any{
			"t":   "ERROR",
			"msg": "FPS/TICK_LENGTH mismatch! Launch both clients at 60 FPS.",
		})
		return
	}

	guestName := msg.PlayerName
	if guestName == "" {
		guestName = c.name
	}
	if guestName == "" {
		guestName = "Player 2"
	}
	c.name = guestName

	token := randomToken()
	r.Seats[2] = &Seat{
		Pid:       2,
		Name:      guestName,
		ModVer:    modVer,
		OS:        guestOS,
		Token:     token,
		Client:    c,
		Connected: true,
		Ready:     true,
	}
	r.UpdatedAt = time.Now()
	c.roomCode = code
	c.pid = 2

	hostName := "Player 1"
	hostModVer := r.ModVer
	hostOS := r.HostOS
	if r.Seats[1] != nil {
		hostName = r.Seats[1].Name
		if r.Seats[1].ModVer != "" {
			hostModVer = r.Seats[1].ModVer
		}
		if r.Seats[1].OS != "" {
			hostOS = r.Seats[1].OS
		}
	}

	log.Printf("[ROOM %s] %s joined as P2 (mod=%s os=%s)", code, guestName, modVer, guestOS)

	joinedPkt := map[string]any{
		"t":              "ROOM_JOINED",
		"code":           code,
		"pid":            2,
		"token":          token,
		"room":           r.RoomJSON,
		"host_name":      hostName,
		"guest_name":     guestName,
		"peer_connected": true,
		"peer_ready":     true,
	}
	if hostModVer != "" {
		joinedPkt["mod_ver"] = hostModVer
	}
	if hostOS != "" {
		joinedPkt["os"] = hostOS
	}
	out.send(c, joinedPkt)
	if r.Seats[1] != nil && r.Seats[1].Client != nil {
		peerPkt := map[string]any{
			"t":          "PEER_JOINED",
			"pid":        2,
			"name":       guestName,
			"room":       r.RoomJSON,
			"peer_ready": true,
		}
		if modVer != "" {
			peerPkt["mod_ver"] = modVer
		}
		if guestOS != "" {
			peerPkt["os"] = guestOS
		}
		out.send(r.Seats[1].Client, peerPkt)
	}
}

func (h *Hub) broadcastRoomStateLocked(r *Room, out *outbox) {
	p1Conn := r.Seats[1] != nil && r.Seats[1].Connected
	p2Conn := r.Seats[2] != nil && r.Seats[2].Connected
	p2Ready := p2Conn && r.Seats[2].Ready
	hostName := "Player 1"
	guestName := "Waiting for P2..."
	if r.Seats[1] != nil {
		hostName = r.Seats[1].Name
	}
	if r.Seats[2] != nil && r.Seats[2].Connected {
		guestName = r.Seats[2].Name
	}
	for pid := 1; pid <= 2; pid++ {
		if r.Seats[pid] != nil && r.Seats[pid].Connected && r.Seats[pid].Client != nil {
			otherConn := p2Conn
			otherReady := p2Ready
			if pid == 2 {
				otherConn = p1Conn
				otherReady = p1Conn
			}
			out.send(r.Seats[pid].Client, map[string]any{
				"t":               "ROOM_STATE",
				"code":            r.Code,
				"room":            r.RoomJSON,
				"peer_connected":  otherConn,
				"peer_ready":      otherReady,
				"host_connected":  p1Conn,
				"guest_connected": p2Conn,
				"host_name":       hostName,
				"guest_name":      guestName,
			})
		}
	}
}

func (h *Hub) onUpdateRoomLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid != 1 || r.Status != "lobby" {
		return
	}
	if len(msg.Room) > maxRoomJSONBytes {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Room config exceeds 64 KB limit."})
		return
	}
	if len(msg.Room) > 0 {
		r.RoomJSON = append(json.RawMessage(nil), msg.Room...)
		r.Meta = parseRoomMeta(r.RoomJSON)
		if r.Meta.Name != "" {
			r.Name = r.Meta.Name
		}
		r.UpdatedAt = time.Now()
		h.broadcastRoomStateLocked(r, out)
	}
}

func applyGuestRoomPatch(roomMap map[string]any, patchRaw json.RawMessage, heroSkillsP2Raw json.RawMessage) bool {
	changed := false
	var patch map[string]any
	if len(patchRaw) > 0 && len(patchRaw) <= 8192 {
		_ = json.Unmarshal(patchRaw, &patch)
	}
	if patch != nil {
		if v, ok := patch["level_idx"].(float64); ok {
			lv := int(v)
			if lv >= 1 && lv <= 999 {
				roomMap["level_idx"] = lv
				changed = true
			}
		}
		if v, ok := patch["level_mode"].(float64); ok {
			lm := int(v)
			if lm >= 1 && lm <= 3 {
				roomMap["level_mode"] = lm
				changed = true
			}
		}
		if v, ok := patch["level_difficulty"].(float64); ok {
			d := int(v)
			if d >= 1 && d <= 4 {
				roomMap["level_difficulty"] = d
				changed = true
			}
		}
		if s, ok := patch["econ_mode"].(string); ok && (s == "independent" || s == "shared") {
			roomMap["econ_mode"] = s
			changed = true
		}
		if s, ok := patch["tower_mode"].(string); ok && (s == "owned" || s == "open") {
			roomMap["tower_mode"] = s
			changed = true
		}
		if b, ok := patch["auto_next_stage"].(bool); ok {
			roomMap["auto_next_stage"] = b
			changed = true
		}
		if b, ok := patch["max_tech"].(bool); ok {
			roomMap["max_tech"] = b
			changed = true
		}
		if s, ok := patch["tower_era"].(string); ok && (s == "all" || s == "modern" || s == "classic") {
			roomMap["tower_era"] = s
			changed = true
		}
		if v, ok := patch["input_delay_turns"].(float64); ok {
			d := int(v)
			if d == 2 || d == 3 || d == 4 || d == 6 || d == 9 || d == 12 {
				roomMap["input_delay_turns"] = d
				changed = true
			}
		}
		if rawTowers, ok := patch["towers"].([]any); ok && len(rawTowers) >= 1 && len(rawTowers) <= 12 {
			seen := make(map[int]bool, len(rawTowers))
			deck := make([]int, 0, len(rawTowers))
			for _, it := range rawTowers {
				if fv, ok := it.(float64); ok {
					tid := int(fv)
					if tid >= 1 && tid <= 59 && !seen[tid] {
						seen[tid] = true
						deck = append(deck, tid)
					}
				}
			}
			if len(deck) >= 1 {
				roomMap["towers"] = deck
				changed = true
			}
		}
		if hs2, ok := patch["hero_skills_p2"].(map[string]any); ok {
			hs, _ := roomMap["hero_skills"].(map[string]any)
			if hs == nil {
				hs = map[string]any{"p1": map[string]any{"mode": "auto"}}
			}
			hs["p2"] = hs2
			roomMap["hero_skills"] = hs
			changed = true
		}
	}
	if len(heroSkillsP2Raw) > 0 && len(heroSkillsP2Raw) <= 4096 {
		var hs2 map[string]any
		if err := json.Unmarshal(heroSkillsP2Raw, &hs2); err == nil && hs2 != nil {
			hs, _ := roomMap["hero_skills"].(map[string]any)
			if hs == nil {
				hs = map[string]any{"p1": map[string]any{"mode": "auto"}}
			}
			hs["p2"] = hs2
			roomMap["hero_skills"] = hs
			changed = true
		}
	}
	return changed
}

func (h *Hub) onSetGuestLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid != 2 || r.Status != "lobby" || r.Seats[2] == nil {
		return
	}
	if msg.Ready != nil {
		r.Seats[2].Ready = *msg.Ready
	}
	if msg.HeroIdx != nil || msg.Reinf != "" || msg.LevelIdx != nil || msg.LevelMode != nil || len(msg.RoomPatch) > 0 || len(msg.HeroSkillsP2) > 0 {
		// Patch P2 seat fields and whitelisted non-cataclysm room fields safely
		var roomMap map[string]any
		if err := json.Unmarshal(r.RoomJSON, &roomMap); err == nil && roomMap != nil {
			if msg.HeroIdx != nil {
				prevH2 := -1
				if heroes, ok := roomMap["heroes"].([]any); ok && len(heroes) >= 2 {
					if fv, ok := heroes[1].(float64); ok {
						prevH2 = int(fv)
					}
					heroes[1] = *msg.HeroIdx
					roomMap["heroes"] = heroes
				} else {
					h1 := 48
					if len(r.Meta.Heroes) >= 1 {
						h1 = r.Meta.Heroes[0]
					}
					roomMap["heroes"] = []int{h1, *msg.HeroIdx}
				}
				if prevH2 != -1 && prevH2 != *msg.HeroIdx {
					if hs, ok := roomMap["hero_skills"].(map[string]any); ok {
						hs["p2"] = map[string]any{"mode": "auto"}
						roomMap["hero_skills"] = hs
					}
				}
			}
			if msg.Reinf != "" {
				reinfVal := sanitizeLabel(msg.Reinf, 40, "default_reinforcement")
				if reinfs, ok := roomMap["reinforcements"].([]any); ok && len(reinfs) >= 2 {
					reinfs[1] = reinfVal
					roomMap["reinforcements"] = reinfs
				} else {
					r1 := "default_reinforcement"
					if reinfs, ok := roomMap["reinforcements"].([]any); ok && len(reinfs) >= 1 {
						if s, ok := reinfs[0].(string); ok && s != "" {
							r1 = s
						}
					}
					roomMap["reinforcements"] = []string{r1, reinfVal}
				}
			}
			if msg.LevelIdx != nil && *msg.LevelIdx >= 1 && *msg.LevelIdx <= 999 {
				roomMap["level_idx"] = *msg.LevelIdx
			}
			if msg.LevelMode != nil && *msg.LevelMode >= 1 && *msg.LevelMode <= 3 {
				roomMap["level_mode"] = *msg.LevelMode
			}
			applyGuestRoomPatch(roomMap, msg.RoomPatch, msg.HeroSkillsP2)
			if b, err := json.Marshal(roomMap); err == nil && len(b) <= maxRoomJSONBytes {
				r.RoomJSON = b
				r.Meta = parseRoomMeta(r.RoomJSON)
			}
		}
	}
	r.UpdatedAt = time.Now()
	h.broadcastRoomStateLocked(r, out)
}

