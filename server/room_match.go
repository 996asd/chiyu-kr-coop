package main

import (
	"bytes"
	"encoding/json"
	"log"
	"strings"
	"time"
	"unicode/utf8"
)

func (h *Hub) onStartMatchLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid != 1 {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Only host can start the match."})
		return
	}
	if r.Status != "lobby" && r.Status != "running" && r.Status != "loading" {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Match cannot start while waiting for reconnect."})
		return
	}
	if r.Seats[2] == nil || !r.Seats[2].Connected {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Wait for P2 to join first!"})
		return
	}
	if len(msg.Cfg) == 0 {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Missing match cfg."})
		return
	}

	cfgMeta := MatchCfgMeta{TurnTicks: 3, InputDelayTurns: 2}
	_ = json.Unmarshal(msg.Cfg, &cfgMeta)
	if cfgMeta.TurnTicks <= 0 || cfgMeta.TurnTicks > 30 {
		cfgMeta.TurnTicks = 3
	}
	if cfgMeta.InputDelayTurns <= 0 {
		cfgMeta.InputDelayTurns = 2
	} else if cfgMeta.InputDelayTurns > 60 {
		cfgMeta.InputDelayTurns = 60
	}

	// Keep room metadata synced with latest chained stage & level_mode
	hasLevel := cfgMeta.LevelIdx >= 1 && cfgMeta.LevelIdx <= 999
	hasMode := cfgMeta.LevelMode >= 1 && cfgMeta.LevelMode <= 3
	if hasLevel || hasMode {
		var roomMap map[string]any
		if err := json.Unmarshal(r.RoomJSON, &roomMap); err == nil && roomMap != nil {
			if hasLevel {
				roomMap["level_idx"] = cfgMeta.LevelIdx
			}
			if hasMode {
				roomMap["level_mode"] = cfgMeta.LevelMode
			}
			if b, err := json.Marshal(roomMap); err == nil && len(b) <= maxRoomJSONBytes {
				r.RoomJSON = b
				r.Meta = parseRoomMeta(r.RoomJSON)
			}
		}
	}

	r.MatchID = cfgMeta.MatchID
	r.MatchCfgRaw = append(json.RawMessage(nil), msg.Cfg...)
	r.TurnTicks = cfgMeta.TurnTicks
	r.InputDelayTurns = cfgMeta.InputDelayTurns
	// Initial delay turns [0..InputDelayTurns-1] are deterministically empty; keep r.Turns strictly in-flight (> HighestCompleteTurn).
	r.Turns = make(map[int]*TurnBucket, 32)
	r.History = make([]SparseTurn, 0, 64)
	r.HistoryBytes = 0
	r.HistoryCapped = false
	r.HistoryCappedAtTurn = -1
	r.HighestCompleteTurn = r.InputDelayTurns - 1
	r.Paused = false
	r.GameSpeed = 1
	r.Status = "loading"
	r.UpdatedAt = time.Now()

	for pid := 1; pid <= 2; pid++ {
		if r.Seats[pid] != nil {
			r.Seats[pid].Loaded = false
			r.Seats[pid].CatchingUp = false
			r.Seats[pid].LastSentTurn = r.InputDelayTurns - 1
		}
	}

	log.Printf("[ROOM %s] START_MATCH level=%d seed=%d turn_ticks=%d delay=%d",
		r.Code, cfgMeta.LevelIdx, cfgMeta.Seed, r.TurnTicks, r.InputDelayTurns)

	pkt := map[string]any{
		"t":               "START_MATCH",
		"code":            r.Code,
		"cfg":             r.MatchCfgRaw,
		"reconnect_grace": int(h.reconnectGrace.Seconds()),
	}
	var targets []*Client
	for pid := 1; pid <= 2; pid++ {
		if r.Seats[pid] != nil && r.Seats[pid].Client != nil {
			targets = append(targets, r.Seats[pid].Client)
		}
	}
	out.broadcast(pkt, targets...)
}

func (h *Hub) onLoadDoneLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid < 1 || c.pid > 2 || r.Seats[c.pid] == nil {
		return
	}
	if msg.MatchID != "" && r.MatchID != "" && msg.MatchID != r.MatchID {
		return
	}
	r.Seats[c.pid].Loaded = true
	log.Printf("[ROOM %s] P%d LOAD_DONE", r.Code, c.pid)

	if r.Status == "loading" && r.Seats[1] != nil && r.Seats[2] != nil && r.Seats[1].Loaded && r.Seats[2].Loaded {
		r.Status = "running"
		r.UpdatedAt = time.Now()
		log.Printf("[ROOM %s] Both loaded -> broadcasting BEGIN_SIM!", r.Code)
		pkt := map[string]any{"t": "BEGIN_SIM"}
		if r.MatchID != "" {
			pkt["match_id"] = r.MatchID
		}
		var targets []*Client
		for pid := 1; pid <= 2; pid++ {
			if r.Seats[pid].Connected && r.Seats[pid].Client != nil {
				targets = append(targets, r.Seats[pid].Client)
			}
		}
		out.broadcast(pkt, targets...)
	}
}

// ingestTurnLocked records a canonical turn for pid, advances HighestCompleteTurn into bounded r.History,
// and optionally relays to the connected peer. When relayOnlyIfNew is true (hot-resume catch-up), duplicate
// already-received turns are not re-relayed.
func (h *Hub) ingestTurnLocked(r *Room, pid int, turnID int, rawInput json.RawMessage, ht *int, hh string, hs string, relayOnlyIfNew bool, out *outbox) {
	if turnID <= r.HighestCompleteTurn {
		return
	}
	rawCmds := bytes.TrimSpace(rawInput)
	if len(rawCmds) == 0 {
		rawCmds = json.RawMessage("[]")
	}

	bucket, exists := r.Turns[turnID]
	if !exists {
		bucket = &TurnBucket{}
		r.Turns[turnID] = bucket
	}
	isNew := false
	// Preserve first canonical turn submission for determinism
	if bucket.Cmds[pid] == nil {
		isNew = true
		bucket.Cmds[pid] = append(json.RawMessage(nil), rawCmds...)
		// Check if SYNC_PAUSE occurred inside cmds to track room paused hint
		if bytes.Contains(rawCmds, []byte(`"SYNC_PAUSE"`)) {
			r.Paused = true
		}
	}
	if r.Seats[pid] != nil && turnID > r.Seats[pid].LastSentTurn {
		r.Seats[pid].LastSentTurn = turnID
	}
	relayCmds := bucket.Cmds[pid]

	// Advance HighestCompleteTurn contiguously while both P1 & P2 exist;
	// delete completed turns from r.Turns and archive only non-empty turns into bounded r.History.
	for {
		next := r.HighestCompleteTurn + 1
		b, ok := r.Turns[next]
		if !ok || b.Cmds[1] == nil || b.Cmds[2] == nil {
			break
		}
		r.HighestCompleteTurn = next
		delete(r.Turns, next)

		e1 := isEmptyJSONArray(b.Cmds[1])
		e2 := isEmptyJSONArray(b.Cmds[2])
		if !e1 || !e2 {
			st := SparseTurn{Turn: next}
			turnBytes := 32
			if !e1 {
				st.C1 = b.Cmds[1]
				turnBytes += len(st.C1)
			}
			if !e2 {
				st.C2 = b.Cmds[2]
				turnBytes += len(st.C2)
			}
			if !r.HistoryCapped && r.HistoryBytes+turnBytes <= maxRoomHistoryBytes {
				r.History = append(r.History, st)
				r.HistoryBytes += turnBytes
			} else if !r.HistoryCapped {
				r.HistoryCapped = true
				r.HistoryCappedAtTurn = next
				log.Printf("[ROOM %s] Sparse history reached %d byte cap at turn %d; further archiving suspended",
					r.Code, maxRoomHistoryBytes, next)
			}
		}
	}

	if relayOnlyIfNew && !isNew {
		return
	}
	// Immediately relay to the other peer if connected (marshaled outside Hub.mu via outbox)
	otherPid := 3 - pid
	other := r.Seats[otherPid]
	if other != nil && other.Connected && other.Client != nil {
		relay := map[string]any{
			"t":    "TURN",
			"turn": turnID,
			"pid":  pid,
			"cmds": relayCmds,
		}
		if ht != nil && hh != "" {
			relay["ht"] = *ht
			relay["hh"] = hh
			if hs != "" {
				relay["hs"] = hs
			}
		}
		h.metricTurnsRelayed.Add(1)
		out.send(other.Client, relay)
	}
}

func (h *Hub) onTurnLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid < 1 || c.pid > 2 || msg.Turn == nil {
		return
	}
	if r.Status == "loading" || r.Turns == nil {
		return
	}

	turnID := *msg.Turn
	pid := c.pid
	if turnID < 0 || turnID > r.HighestCompleteTurn+maxTurnAheadWindow {
		log.Printf("[ROOM %s] Rejected out-of-window TURN from P%d: turn=%d highest=%d",
			r.Code, pid, turnID, r.HighestCompleteTurn)
		out.send(c, map[string]any{"t": "ERROR", "msg": "TURN sequence out of valid window."})
		return
	}
	if len(msg.Cmds) > maxTurnCmdsBytes {
		log.Printf("[ROOM %s] Rejected oversized TURN cmds from P%d: %d bytes", r.Code, pid, len(msg.Cmds))
		out.send(c, map[string]any{"t": "ERROR", "msg": "TURN cmds exceeds 64 KB limit."})
		return
	}
	h.ingestTurnLocked(r, pid, turnID, msg.Cmds, msg.HT, msg.HH, msg.HS, false, out)
}

func (h *Hub) onSyncResumeLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid < 1 || c.pid > 2 {
		return
	}
	r.Paused = false
	other := r.Seats[3-c.pid]
	if other != nil && other.Connected && other.Client != nil {
		out.send(other.Client, map[string]any{
			"t":   "SYNC_RESUME",
			"pid": c.pid,
		})
	}
}

func (h *Hub) onSyncSpeedLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid < 1 || c.pid > 2 {
		return
	}
	spd := msg.Speed
	if spd != 1 && spd != 2 {
		spd = 1
	}
	r.GameSpeed = spd
	pkt := map[string]any{
		"t":     "SYNC_SPEED",
		"pid":   c.pid,
		"speed": spd,
	}
	var targets []*Client
	for pid := 1; pid <= 2; pid++ {
		if r.Seats[pid] != nil && r.Seats[pid].Connected && r.Seats[pid].Client != nil {
			targets = append(targets, r.Seats[pid].Client)
		}
	}
	out.broadcast(pkt, targets...)
}


func (h *Hub) onMatchFlowLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode == "" || c.pid < 1 || c.pid > 2 {
		return
	}
	if msg.Action != "next" && msg.Action != "restart" && msg.Action != "cancel_auto" && msg.Action != "stats_open" && msg.Action != "stats_close" {
		return
	}
	r, ok := h.rooms[c.roomCode]
	if !ok {
		return
	}
	other := r.Seats[3-c.pid]
	if other == nil || !other.Connected || other.Client == nil {
		return
	}
	pkt := map[string]any{
		"t":      "MATCH_FLOW",
		"pid":    c.pid,
		"action": msg.Action,
	}
	if msg.LevelIdx != nil && *msg.LevelIdx >= 1 && *msg.LevelIdx <= 999 {
		pkt["level_idx"] = *msg.LevelIdx
	}
	if msg.LevelMode != nil && *msg.LevelMode >= 1 && *msg.LevelMode <= 3 {
		pkt["level_mode"] = *msg.LevelMode
	}
	if msg.Auto != nil {
		pkt["auto"] = *msg.Auto
	}
	out.send(other.Client, pkt)
}

func (h *Hub) onVoiceLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode == "" || c.pid < 1 || c.pid > 2 {
		return
	}
	if len(msg.VoiceData) == 0 || len(msg.VoiceData) > 2048 {
		return
	}
	r, ok := h.rooms[c.roomCode]
	if !ok {
		return
	}
	other := r.Seats[3-c.pid]
	if other == nil || !other.Connected || other.Client == nil {
		return
	}
	out.sendDropIfBusy(other.Client, map[string]any{
		"t":   "VOICE",
		"pid": c.pid,
		"d":   msg.VoiceData,
		"l":   msg.VoiceLevel,
	})
}

func sanitizeChatText(raw string, maxBytes int) string {
	if raw == "" || maxBytes <= 0 {
		return ""
	}
	var b strings.Builder
	b.Grow(min(len(raw), maxBytes))
	bytesUsed := 0
	for _, r := range raw {
		if r == utf8.RuneError {
			continue
		}
		if r == '\r' || r == '\n' || r == '\t' {
			r = ' '
		} else if r < 0x20 || r == 0x7F {
			continue
		}
		rl := utf8.RuneLen(r)
		if rl <= 0 || bytesUsed+rl > maxBytes {
			break
		}
		b.WriteRune(r)
		bytesUsed += rl
	}
	return strings.TrimSpace(b.String())
}

func (h *Hub) onChatLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode == "" || c.pid < 1 || c.pid > 2 {
		return
	}
	now := time.Now()
	if c.chatWindowStart.IsZero() || now.Sub(c.chatWindowStart) >= 5*time.Second {
		c.chatWindowStart = now
		c.chatWindowCount = 0
	}
	if c.chatWindowCount >= 12 {
		return
	}
	clean := sanitizeChatText(msg.Text, 240)
	if clean == "" {
		return
	}
	r, ok := h.rooms[c.roomCode]
	if !ok {
		return
	}
	other := r.Seats[3-c.pid]
	if other == nil || !other.Connected || other.Client == nil {
		return
	}
	c.chatWindowCount++
	r.UpdatedAt = now
	out.send(other.Client, map[string]any{
		"t":    "CHAT",
		"pid":  c.pid,
		"text": clean,
	})
}

func (h *Hub) onDesyncDiagLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode == "" || c.pid < 1 || c.pid > 2 {
		return
	}
	r, ok := h.rooms[c.roomCode]
	if !ok {
		return
	}
	other := r.Seats[3-c.pid]
	if other == nil || !other.Connected || other.Client == nil {
		return
	}
	pkt := map[string]any{
		"t":    "DESYNC_DIAG",
		"pid":  c.pid,
		"tick": msg.Tick,
		"hash": msg.Hash,
		"snap": msg.Snap,
		"ents": msg.Ents,
	}
	if sub := bytes.TrimSpace(msg.Sub); len(sub) > 0 && len(sub) <= maxDesyncSubBytes && !bytes.Equal(sub, []byte("null")) && json.Valid(sub) {
		pkt["sub"] = append(json.RawMessage(nil), sub...)
	}
	out.send(other.Client, pkt)
}

