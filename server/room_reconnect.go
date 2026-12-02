package main

import (
	"fmt"
	"log"
	"sort"
	"strings"
	"time"
)

func (h *Hub) handleDisconnectLocked(c *Client, explicitLeave bool, out *outbox) {
	code := c.roomCode
	pid := c.pid
	c.roomCode = ""
	c.pid = 0

	r, ok := h.rooms[code]
	if !ok || pid < 1 || pid > 2 {
		return
	}
	seat := r.Seats[pid]
	if seat == nil || seat.Client != c {
		return
	}

	seat.Client = nil
	seat.Connected = false
	seat.Disconnected = time.Now()
	r.UpdatedAt = time.Now()

	otherPid := 3 - pid
	other := r.Seats[otherPid]

	// Case 1: Explicit LEAVE_ROOM -> immediate clean teardown (no reconnect window)
	if explicitLeave {
		if pid == 1 || r.Status != "lobby" {
			log.Printf("[ROOM %s] P%d left (status=%s explicit=true) -> closing room", code, pid, r.Status)
			if other != nil && other.Connected && other.Client != nil {
				out.send(other.Client, map[string]any{
					"t":      "ROOM_CLOSED",
					"reason": fmt.Sprintf("P%d left the room.", pid),
				})
				other.Client.roomCode = ""
				other.Client.pid = 0
			}
			h.deleteRoomLocked(code)
		} else {
			// Guest explicitly left lobby -> keep Host room open
			log.Printf("[ROOM %s] P2 explicitly left lobby; keeping room open for Host", code)
			r.Seats[2] = nil
			if other != nil && other.Connected && other.Client != nil {
				out.send(other.Client, map[string]any{
					"t":   "PEER_LEFT",
					"pid": 2,
				})
				h.broadcastRoomStateLocked(r, out)
			}
		}
		return
	}

	// Case 2: Unexpected TCP drop while in lobby (e.g. SakuraFrp blip or post-match stall)
	// Hold the seat for lobbyReconnectGrace (30s) so the client can seamlessly auto-rejoin via RECONNECT.
	if r.Status == "lobby" {
		lobbyGrace := h.lobbyReconnectGrace
		if lobbyGrace <= 0 {
			lobbyGrace = defaultLobbyReconnectGrace
		}
		log.Printf("[ROOM %s] P%d TCP dropped in lobby; holding seat for %v", code, pid, lobbyGrace)
		h.broadcastRoomStateLocked(r, out)
		return
	}

	// Case 3: Unexpected mid-match TCP drop -> hold match in waiting_reconnect for fast-forward catch-up!
	r.Status = "waiting_reconnect"
	log.Printf("[ROOM %s] P%d dropped mid-match (highestCompleteTurn=%d); holding seat for %v",
		code, pid, r.HighestCompleteTurn, h.reconnectGrace)

	if other != nil && other.Connected && other.Client != nil {
		out.send(other.Client, map[string]any{
			"t":             "PEER_DISCONNECTED",
			"pid":           pid,
			"can_reconnect": true,
			"timeout":       int(h.reconnectGrace.Seconds()),
		})
	}
}

func collectExtraTurnsLocked(r *Room, minTurn int) []ExtraTurn {
	extraKeys := make([]int, 0, len(r.Turns))
	for t := range r.Turns {
		if t >= minTurn {
			extraKeys = append(extraKeys, t)
		}
	}
	sort.Ints(extraKeys)
	extra := make([]ExtraTurn, 0, len(extraKeys)*2)
	for _, t := range extraKeys {
		b := r.Turns[t]
		if b == nil {
			continue
		}
		for p := 1; p <= 2; p++ {
			if b.Cmds[p] != nil {
				extra = append(extra, ExtraTurn{
					Turn: t,
					Pid:  p,
					Cmds: b.Cmds[p],
				})
			}
		}
	}
	return extra
}

func (h *Hub) onReconnectLocked(c *Client, msg *IncomingMsg, out *outbox) {
	if c.roomCode != "" {
		h.handleDisconnectLocked(c, true, out)
	}

	code := strings.ToUpper(strings.TrimSpace(msg.Code))
	r, ok := h.rooms[code]
	if !ok {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: room " + code + " not found or expired."})
		return
	}
	isLobbyReconnect := (r.Status == "lobby" && len(r.MatchCfgRaw) == 0)
	if !isLobbyReconnect && len(r.MatchCfgRaw) == 0 {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: match has not started."})
		return
	}
	pid := msg.Pid
	if pid != 1 && pid != 2 {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: invalid player slot."})
		return
	}
	seat := r.Seats[pid]
	if seat == nil {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: player seat empty."})
		return
	}
	if seat.Token != "" && msg.Token != seat.Token {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: invalid session token."})
		return
	}

	// Version/script check
	if r.ScriptHash != "" && msg.ScriptHash != "" && r.ScriptHash != msg.ScriptHash {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: FL script hash mismatch."})
		return
	}

	// Check whether in-memory 0-loading hot-resume can serve [want_from_turn .. HighestCompleteTurn] + in-flight r.Turns
	canHotResume := false
	wantFrom := 0
	if !isLobbyReconnect && msg.HotResume && msg.WantFromTurn != nil && *msg.WantFromTurn >= 0 {
		wantFrom = *msg.WantFromTurn
		sameMatch := (msg.MatchID == "" || r.MatchID == "" || msg.MatchID == r.MatchID)
		historyIntact := !r.HistoryCapped
		if sameMatch && historyIntact && r.Status != "loading" && seat.Loaded && r.Turns != nil {
			canHotResume = true
		} else {
			log.Printf("[ROOM %s] P%d HOT_RESUME fallback to cold reconnect (sameMatch=%v capped=%v wantFrom=%d highest=%d status=%s loaded=%v)",
				code, pid, sameMatch, r.HistoryCapped, wantFrom, r.HighestCompleteTurn, r.Status, seat.Loaded)
		}
	}

	if !isLobbyReconnect && !canHotResume && r.HistoryCapped {
		out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: match history exceeded server memory cap."})
		return
	}

	// If old zombie socket still attached, detach it cleanly and close AFTER Hub.mu.Unlock()
	if seat.Client != nil && seat.Client != c {
		oldClient := seat.Client
		oldClient.roomCode = ""
		oldClient.pid = 0
		out.closeLater(oldClient)
	}

	seat.Client = c
	seat.Connected = true
	seat.Disconnected = time.Time{}
	c.roomCode = code
	c.pid = pid
	r.UpdatedAt = time.Now()

	if isLobbyReconnect {
		seat.CatchingUp = false
		seat.Loaded = false
		p1Conn := r.Seats[1] != nil && r.Seats[1].Connected
		p2Conn := r.Seats[2] != nil && r.Seats[2].Connected
		otherConn := p2Conn
		otherReady := p2Conn && r.Seats[2].Ready
		if pid == 2 {
			otherConn = p1Conn
			otherReady = p1Conn
		}
		hostName := "Player 1"
		guestName := "Waiting for P2..."
		if r.Seats[1] != nil {
			hostName = r.Seats[1].Name
		}
		if r.Seats[2] != nil && r.Seats[2].Connected {
			guestName = r.Seats[2].Name
		}
		log.Printf("[ROOM %s] P%d lobby RECONNECT accepted! peer_connected=%v", code, pid, otherConn)
		out.send(c, map[string]any{
			"t":              "ROOM_REJOINED",
			"code":           code,
			"pid":            pid,
			"token":          seat.Token,
			"room":           r.RoomJSON,
			"host_name":      hostName,
			"guest_name":     guestName,
			"peer_connected": otherConn,
			"peer_ready":     otherReady,
		})
		h.broadcastRoomStateLocked(r, out)
		return
	}

	if canHotResume {
		// Ingest any locally-buffered turns submitted by the reconnecting peer before scanning sparse history + in-flight turns
		for _, mt := range msg.MyTurns {
			if mt.Turn < 0 || mt.Turn > r.HighestCompleteTurn+maxTurnAheadWindow || len(mt.Cmds) > maxTurnCmdsBytes {
				continue
			}
			h.ingestTurnLocked(r, pid, mt.Turn, mt.Cmds, nil, "", "", true, out)
		}
		if r.HistoryCapped && wantFrom <= r.HighestCompleteTurn {
			seat.Client = nil
			seat.Connected = false
			seat.Disconnected = time.Now()
			r.Status = "waiting_reconnect"
			c.roomCode = ""
			c.pid = 0
			out.send(c, map[string]any{"t": "ERROR", "msg": "Reconnect failed: match history exceeded server memory cap."})
			return
		}

		seat.CatchingUp = false
		seat.Loaded = true
		targetTurn := r.HighestCompleteTurn

		// Joint scan 1: finalized sparse history filtered to turn_id >= want_from_turn (copied for lock-free marshal)
		hotTurns := make([]SparseTurn, 0, 16)
		for _, st := range r.History {
			if st.Turn >= wantFrom && st.Turn <= targetTurn {
				hotTurns = append(hotTurns, st)
			}
		}
		// Joint scan 2: in-flight r.Turns filtered to turn_id >= max(want_from_turn, targetTurn+1)
		minExtra := targetTurn + 1
		if wantFrom > minExtra {
			minExtra = wantFrom
		}
		extra := collectExtraTurnsLocked(r, minExtra)

		myNextSendTurn := seat.LastSentTurn + 1
		if myNextSendTurn < r.InputDelayTurns {
			myNextSendTurn = r.InputDelayTurns
		}

		bothReady := r.Seats[1] != nil && r.Seats[2] != nil &&
			r.Seats[1].Connected && r.Seats[2].Connected &&
			r.Seats[1].Loaded && r.Seats[2].Loaded &&
			!r.Seats[1].CatchingUp && !r.Seats[2].CatchingUp

		h.metricHotResumes.Add(1)
		log.Printf("[ROOM %s] P%d HOT_RESUME accepted! want_from=%d highest=%d sparse=%d extra=%d my_next_send=%d both_ready=%v",
			code, pid, wantFrom, targetTurn, len(hotTurns), len(extra), myNextSendTurn, bothReady)

		out.send(c, map[string]any{
			"t":                     "RECONNECT_STATE",
			"hot_resume":            true,
			"code":                  code,
			"pid":                   pid,
			"token":                 seat.Token,
			"match_id":              r.MatchID,
			"want_from_turn":        wantFrom,
			"highest_complete_turn": targetTurn,
			"target_turn":           targetTurn,
			"turns":                 hotTurns,
			"extra_turns":           extra,
			"my_next_send_turn":     myNextSendTurn,
			"peer_ready":            bothReady,
			"game_speed":            r.GameSpeed,
			"paused":                r.Paused,
		})

		if bothReady {
			r.Status = "running"
			r.UpdatedAt = time.Now()
			pkt := map[string]any{
				"t":          "PEER_RECONNECTED",
				"pid":        pid,
				"hot_resume": true,
				"paused":     r.Paused,
				"game_speed": r.GameSpeed,
			}
			var targets []*Client
			for p := 1; p <= 2; p++ {
				if r.Seats[p] != nil && r.Seats[p].Client != nil {
					targets = append(targets, r.Seats[p].Client)
				}
			}
			out.broadcast(pkt, targets...)
		}
		return
	}

	seat.CatchingUp = true
	seat.Loaded = true

	targetTurn := r.HighestCompleteTurn

	// Bounded Sparse History: copy slice under Hub.mu; heavy JSON marshaling happens after Hub.mu.Unlock()!
	history := make([]SparseTurn, len(r.History))
	copy(history, r.History)

	// Collect any in-flight turns > targetTurn already sent by either peer so nothing in flight is lost
	extra := collectExtraTurnsLocked(r, targetTurn+1)

	myNextSendTurn := seat.LastSentTurn + 1
	if myNextSendTurn < r.InputDelayTurns {
		myNextSendTurn = r.InputDelayTurns
	}

	h.metricColdReconnects.Add(1)
	log.Printf("[ROOM %s] P%d RECONNECT accepted! target_turn=%d non_empty_turns=%d extra=%d my_next_send=%d",
		code, pid, targetTurn, len(history), len(extra), myNextSendTurn)

	out.send(c, map[string]any{
		"t":                 "RECONNECT_STATE",
		"code":              code,
		"pid":               pid,
		"token":             seat.Token,
		"cfg":               r.MatchCfgRaw,
		"target_turn":       targetTurn,
		"turns":             history,
		"extra_turns":       extra,
		"my_next_send_turn": myNextSendTurn,
		"game_speed":        r.GameSpeed,
		"paused":            r.Paused,
	})

	// Inform teammate that reconnection & fast-forward is in progress
	other := r.Seats[3-pid]
	if other != nil && other.Connected && other.Client != nil {
		out.send(other.Client, map[string]any{
			"t":           "PEER_RECONNECTING",
			"pid":         pid,
			"target_turn": targetTurn,
		})
	}
}

func (h *Hub) onReconnectDoneLocked(c *Client, msg *IncomingMsg, out *outbox) {
	r, ok := h.rooms[c.roomCode]
	if !ok || c.pid < 1 || c.pid > 2 || r.Seats[c.pid] == nil {
		return
	}
	r.Seats[c.pid].CatchingUp = false
	log.Printf("[ROOM %s] P%d RECONNECT_DONE at tick=%d hash=%s", r.Code, c.pid, msg.Tick, msg.Hash)

	bothReady := r.Seats[1] != nil && r.Seats[2] != nil &&
		r.Seats[1].Connected && r.Seats[2].Connected &&
		r.Seats[1].Loaded && r.Seats[2].Loaded &&
		!r.Seats[1].CatchingUp && !r.Seats[2].CatchingUp

	if bothReady {
		r.Status = "running"
		r.UpdatedAt = time.Now()
		log.Printf("[ROOM %s] Both peers synced after reconnect -> resuming live 60Hz lockstep!", r.Code)
		pkt := map[string]any{
			"t":          "PEER_RECONNECTED",
			"pid":        c.pid,
			"paused":     r.Paused,
			"game_speed": r.GameSpeed,
		}
		var targets []*Client
		for pid := 1; pid <= 2; pid++ {
			if r.Seats[pid].Client != nil {
				targets = append(targets, r.Seats[pid].Client)
			}
		}
		out.broadcast(pkt, targets...)
	}
}
