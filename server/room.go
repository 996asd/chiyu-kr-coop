package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"log"
	"math/big"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	roomCodeAlphabet           = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	defaultLobbyReconnectGrace = 30 * time.Second
	defaultPreHelloTimeout     = 10 * time.Second
	pwMaxFailures              = 5
	defaultPwLockDuration      = 60 * time.Second
	maxRoomJSONBytes           = 64 * 1024       // 64 KB hard cap on lobby RoomJSON
	maxTurnCmdsBytes           = 64 * 1024       // 64 KB hard cap on single TURN.cmds payload
	maxTurnAheadWindow         = 256             // Reject turnID > HighestCompleteTurn + 256
	maxRoomHistoryBytes        = 8 * 1024 * 1024 // 8 MB hard cap on per-room sparse history
	maxDesyncSubBytes          = 2048            // 2 KB hard cap on DESYNC_DIAG subsystem hash JSON
)

// outbox enqueues lightweight outbound frames directly into each Client's FIFO sendCh under Hub.mu
// (zero json.Marshal under lock — JSON encoding runs inside each Client.writeLoop()) while deferring
// c.Close() syscalls until after Hub.mu.Unlock(). This guarantees strict per-client FIFO ordering
// across goroutines (e.g. RECONNECT_STATE ALWAYS precedes subsequent TURN / PEER_RECONNECTED frames).
type outbox struct {
	close []*Client
}

func (o *outbox) send(c *Client, payload any) {
	if c == nil || payload == nil {
		return
	}
	if !c.tryEnqueue(outboundFrame{payload: payload}) {
		o.closeLater(c)
	}
}

func (o *outbox) broadcast(payload any, clients ...*Client) {
	if payload == nil {
		return
	}
	f := outboundFrame{payload: payload}
	for _, c := range clients {
		if c != nil && !c.tryEnqueue(f) {
			o.closeLater(c)
		}
	}
}

func (o *outbox) sendDropIfBusy(c *Client, payload any) {
	if c == nil || payload == nil {
		return
	}
	c.tryEnqueueDropIfBusy(outboundFrame{payload: payload})
}

func (o *outbox) closeLater(c *Client) {
	if c != nil {
		o.close = append(o.close, c)
	}
}

func (o *outbox) flush() {
	for _, c := range o.close {
		c.Close()
	}
}

type pwFailRecord struct {
	fails       int
	lockedUntil time.Time
	lastAttempt time.Time
}

type Seat struct {
	Pid          int
	Name         string
	ModVer       string
	OS           string
	Token        string
	Client       *Client
	Connected    bool
	Ready        bool
	Loaded       bool
	CatchingUp   bool
	LastSentTurn int
	Disconnected time.Time
}

type TurnBucket struct {
	Cmds [3]json.RawMessage // index 1 = P1, index 2 = P2
}

type Room struct {
	Code       string
	Name       string
	HostIP     string
	Password   string
	Public     bool
	Status     string // "lobby" | "loading" | "running" | "waiting_reconnect"
	CreatedAt  time.Time
	UpdatedAt  time.Time

	// Version & determinism lock
	ModVer     string
	HostOS     string
	FLVer      string
	ScriptHash string
	TickLen    float64

	// Lobby room settings (raw JSON + parsed summary)
	RoomJSON json.RawMessage
	Meta     RoomMeta

	// Seats: index 1 = P1 (Host), index 2 = P2 (Guest)
	Seats [3]*Seat

	// Active match lockstep cache for fast-forward reconnect (Bounded Sparse History)
	MatchID             string
	MatchCfgRaw         json.RawMessage
	TurnTicks           int
	InputDelayTurns     int
	Turns               map[int]*TurnBucket // Only holds in-flight turns (> HighestCompleteTurn)
	History             []SparseTurn        // Archived non-empty finalized turns (<= HighestCompleteTurn)
	HistoryBytes        int                 // Cumulative byte size of History (capped at maxRoomHistoryBytes)
	HistoryCapped       bool                // True once History hit maxRoomHistoryBytes
	HistoryCappedAtTurn int                 // First finalized turn omitted due to maxRoomHistoryBytes (-1 if uncapped)
	HighestCompleteTurn int
	Paused              bool
	GameSpeed           int
}

type Hub struct {
	mu                  sync.Mutex
	rooms               map[string]*Room
	clients             map[*Client]bool
	clientOS            map[*Client]string
	ipConns             map[string]int
	pwFails             map[string]*pwFailRecord
	nextClientID        int64
	maxRooms            int
	maxConns            int
	maxPerIP            int
	maxRoomsPerIP       int
	reconnectGrace      time.Duration
	lobbyReconnectGrace time.Duration
	preHelloTimeout     time.Duration
	pwLockDuration      time.Duration
	startedAt           time.Time
	reports             *ReportStore

	// Zero-dependency atomic Golden Signals for /health
	metricActiveRooms      atomic.Int64
	metricActiveConns      atomic.Int64
	metricTurnsRelayed     atomic.Int64
	metricHotResumes       atomic.Int64
	metricColdReconnects   atomic.Int64
	metricLimitRejects     atomic.Int64
	metricSlowDrops        atomic.Int64
	metricVoiceDrops       atomic.Int64
	metricPreHelloTimeouts atomic.Int64
	metricPwLockRejects    atomic.Int64
}

func NewHub(maxRooms int, reconnectGrace time.Duration) *Hub {
	return NewHubWithLimits(maxRooms, 500, 16, 4, reconnectGrace)
}

func NewHubWithLimits(maxRooms, maxConns, maxPerIP, maxRoomsPerIP int, reconnectGrace time.Duration) *Hub {
	if maxRooms <= 0 {
		maxRooms = 200
	}
	if maxConns <= 0 {
		maxConns = 500
	}
	if maxPerIP <= 0 {
		maxPerIP = 16
	}
	if maxRoomsPerIP <= 0 {
		maxRoomsPerIP = 4
	}
	return &Hub{
		rooms:               make(map[string]*Room),
		clients:             make(map[*Client]bool),
		clientOS:            make(map[*Client]string),
		ipConns:             make(map[string]int),
		pwFails:             make(map[string]*pwFailRecord),
		maxRooms:            maxRooms,
		maxConns:            maxConns,
		maxPerIP:            maxPerIP,
		maxRoomsPerIP:       maxRoomsPerIP,
		reconnectGrace:      reconnectGrace,
		lobbyReconnectGrace: defaultLobbyReconnectGrace,
		preHelloTimeout:     defaultPreHelloTimeout,
		pwLockDuration:      defaultPwLockDuration,
		startedAt:           time.Now(),
	}
}

func (h *Hub) getPreHelloTimeout() time.Duration {
	if h == nil || h.preHelloTimeout <= 0 {
		return defaultPreHelloTimeout
	}
	return h.preHelloTimeout
}

func (h *Hub) getPwLockDuration() time.Duration {
	if h == nil || h.pwLockDuration <= 0 {
		return defaultPwLockDuration
	}
	return h.pwLockDuration
}

func (h *Hub) addRoomLocked(r *Room) {
	h.rooms[r.Code] = r
	h.metricActiveRooms.Store(int64(len(h.rooms)))
}

func (h *Hub) deleteRoomLocked(code string) {
	delete(h.rooms, code)
	h.metricActiveRooms.Store(int64(len(h.rooms)))
}

func randomCode(length int) string {
	b := make([]byte, length)
	max := big.NewInt(int64(len(roomCodeAlphabet)))
	for i := 0; i < length; i++ {
		n, err := rand.Int(rand.Reader, max)
		if err != nil {
			b[i] = roomCodeAlphabet[i%len(roomCodeAlphabet)]
		} else {
			b[i] = roomCodeAlphabet[n.Int64()]
		}
	}
	return string(b)
}

func randomToken() string {
	buf := make([]byte, 12)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}

func sanitizeLabel(s string, maxRunes int, fallback string) string {
	var b strings.Builder
	count := 0
	for _, r := range strings.TrimSpace(s) {
		if r < 0x20 || r == 0x7f {
			continue
		}
		if count >= maxRunes {
			break
		}
		b.WriteRune(r)
		count++
	}
	out := strings.TrimSpace(b.String())
	if out == "" {
		return fallback
	}
	return out
}

func (h *Hub) TryRegisterClient(c *Client) (int64, string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.clients) >= h.maxConns {
		h.metricLimitRejects.Add(1)
		return 0, "global connection limit reached"
	}
	if c.remoteIP != "" && !isLoopbackIP(c.remoteIP) {
		if h.ipConns[c.remoteIP] >= h.maxPerIP {
			h.metricLimitRejects.Add(1)
			return 0, "per-IP connection limit reached"
		}
		h.ipConns[c.remoteIP]++
	}
	h.nextClientID++
	c.id = h.nextClientID
	h.clients[c] = true
	h.metricActiveConns.Store(int64(len(h.clients)))
	return c.id, ""
}

func (h *Hub) RegisterClient(c *Client) int64 {
	id, _ := h.TryRegisterClient(c)
	return id
}

func (h *Hub) setClientOSLocked(c *Client, rawOS string) string {
	clean := sanitizeLabel(rawOS, 32, "")
	if clean != "" {
		if h.clientOS == nil {
			h.clientOS = make(map[*Client]string)
		}
		h.clientOS[c] = clean
	}
	return clean
}

func (h *Hub) getClientOSLocked(c *Client) string {
	if h.clientOS == nil {
		return ""
	}
	return h.clientOS[c]
}

func (h *Hub) UnregisterClient(c *Client) {
	var out outbox
	h.mu.Lock()
	if h.clients[c] {
		delete(h.clients, c)
		h.metricActiveConns.Store(int64(len(h.clients)))
		if c.remoteIP != "" && !isLoopbackIP(c.remoteIP) {
			if h.ipConns[c.remoteIP] > 1 {
				h.ipConns[c.remoteIP]--
			} else {
				delete(h.ipConns, c.remoteIP)
			}
		}
	}
	if h.clientOS != nil {
		delete(h.clientOS, c)
	}
	if c.roomCode != "" {
		h.handleDisconnectLocked(c, false, &out)
	}
	h.mu.Unlock()
	out.flush()
}

func (h *Hub) BroadcastShutdown(reason string) []*Client {
	h.mu.Lock()
	snapshot := make([]*Client, 0, len(h.clients))
	for c := range h.clients {
		snapshot = append(snapshot, c)
	}
	h.mu.Unlock()
	if len(snapshot) == 0 {
		return nil
	}
	line, err := encodeLine(map[string]any{
		"t":   "ERROR",
		"msg": reason,
	})
	if err != nil {
		return snapshot
	}
	for _, c := range snapshot {
		c.SendRaw(line)
	}
	return snapshot
}

func (h *Hub) CloseAllClients() {
	h.mu.Lock()
	snapshot := make([]*Client, 0, len(h.clients))
	for c := range h.clients {
		snapshot = append(snapshot, c)
	}
	h.mu.Unlock()
	for _, c := range snapshot {
		c.Close()
	}
}

func (h *Hub) SetReportStore(store *ReportStore) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.reports = store
}

func (h *Hub) ReportsEnabled() bool {
	return h.reports != nil && h.reports.Enabled()
}

func (h *Hub) Stats() map[string]any {
	h.mu.Lock()
	activeMatches := 0
	for _, r := range h.rooms {
		if r.Status != "lobby" {
			activeMatches++
		}
	}
	clientsCount := len(h.clients)
	roomsCount := len(h.rooms)
	reportsEnabled := h.ReportsEnabled()
	rs := h.reports
	h.mu.Unlock()

	stats := map[string]any{
		"server_ver":         ServerVersion,
		"proto":              ProtocolVer,
		"uptime_sec":         int64(time.Since(h.startedAt).Seconds()),
		"clients":            clientsCount,
		"rooms":              roomsCount,
		"active_matches":     activeMatches,
		"active_rooms":       h.metricActiveRooms.Load(),
		"active_conns":       h.metricActiveConns.Load(),
		"turns_relayed":      h.metricTurnsRelayed.Load(),
		"hot_resumes":        h.metricHotResumes.Load(),
		"cold_reconnects":    h.metricColdReconnects.Load(),
		"goroutines":         runtime.NumGoroutine(),
		"limit_rejects":      h.metricLimitRejects.Load(),
		"slow_drops":         h.metricSlowDrops.Load(),
		"voice_drops":        h.metricVoiceDrops.Load(),
		"pre_hello_timeouts": h.metricPreHelloTimeouts.Load(),
		"pw_lock_rejects":    h.metricPwLockRejects.Load(),
		"reports_enabled":    reportsEnabled,
	}
	if rs != nil && rs.Enabled() {
		stats["reports_count"] = rs.Count()
	}
	return stats
}

func (h *Hub) RunJanitor(stop <-chan struct{}) {
	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return
		case <-ticker.C:
			h.cleanupExpiredRooms()
		}
	}
}

func (h *Hub) cleanupExpiredRooms() {
	var out outbox
	h.mu.Lock()
	now := time.Now()
	for code, r := range h.rooms {
		p1Conn := r.Seats[1] != nil && r.Seats[1].Connected
		p2Conn := r.Seats[2] != nil && r.Seats[2].Connected

		if r.Status == "lobby" {
			lobbyGrace := h.lobbyReconnectGrace
			if lobbyGrace <= 0 {
				lobbyGrace = defaultLobbyReconnectGrace
			}
			if !p1Conn && !p2Conn && now.Sub(r.UpdatedAt) > lobbyGrace {
				h.deleteRoomLocked(code)
				log.Printf("[HUB] Cleaned empty lobby room %s", code)
				continue
			}
			if !p1Conn && r.Seats[1] != nil && !r.Seats[1].Disconnected.IsZero() && now.Sub(r.Seats[1].Disconnected) > lobbyGrace {
				log.Printf("[HUB] Lobby room %s host reconnect grace expired; closing room", code)
				if r.Seats[2] != nil && r.Seats[2].Connected && r.Seats[2].Client != nil {
					out.send(r.Seats[2].Client, map[string]any{
						"t":      "ROOM_CLOSED",
						"reason": "Host disconnected",
					})
					r.Seats[2].Client.roomCode = ""
					r.Seats[2].Client.pid = 0
				}
				h.deleteRoomLocked(code)
				continue
			}
			if !p2Conn && r.Seats[2] != nil && !r.Seats[2].Disconnected.IsZero() && now.Sub(r.Seats[2].Disconnected) > lobbyGrace {
				log.Printf("[HUB] Lobby room %s P2 reconnect grace expired; releasing P2 seat", code)
				r.Seats[2] = nil
				if r.Seats[1] != nil && r.Seats[1].Connected && r.Seats[1].Client != nil {
					out.send(r.Seats[1].Client, map[string]any{
						"t":   "PEER_LEFT",
						"pid": 2,
					})
					h.broadcastRoomStateLocked(r, &out)
				}
			}
			continue
		}

		// In active match / waiting_reconnect: expire if any seat exceeded grace window or both gone too long
		expired := false
		for pid := 1; pid <= 2; pid++ {
			s := r.Seats[pid]
			if s != nil && !s.Connected && !s.Disconnected.IsZero() && now.Sub(s.Disconnected) > h.reconnectGrace {
				expired = true
			}
		}
		if expired {
			log.Printf("[HUB] Room %s reconnect grace expired; closing room", code)
			var notify []*Client
			for pid := 1; pid <= 2; pid++ {
				if r.Seats[pid] != nil && r.Seats[pid].Client != nil {
					notify = append(notify, r.Seats[pid].Client)
					r.Seats[pid].Client.roomCode = ""
					r.Seats[pid].Client.pid = 0
				}
			}
			out.broadcast(map[string]any{
				"t":      "ROOM_CLOSED",
				"reason": "Reconnect window expired",
			}, notify...)
			h.deleteRoomLocked(code)
		}
	}
	// Prune stale password failure trackers to bound map memory under IP spray
	for ip, rec := range h.pwFails {
		if now.After(rec.lockedUntil) && now.Sub(rec.lastAttempt) > 5*time.Minute {
			delete(h.pwFails, ip)
		}
	}
	h.mu.Unlock()
	out.flush()
}

func (h *Hub) buildRoomListLocked() []RoomSummary {
	list := make([]RoomSummary, 0, len(h.rooms))
	for _, r := range h.rooms {
		if !r.Public || r.Status != "lobby" {
			continue
		}
		players := 0
		hostName := "Host"
		if r.Seats[1] != nil && r.Seats[1].Connected {
			players++
			hostName = r.Seats[1].Name
		}
		if r.Seats[2] != nil && r.Seats[2].Connected {
			players++
		}
		if players == 0 {
			continue
		}
		name := r.Name
		if name == "" {
			name = r.Meta.Name
		}
		if name == "" {
			name = "KR-MP Room " + r.Code
		}
		list = append(list, RoomSummary{
			Code:            r.Code,
			Name:            name,
			HostName:        hostName,
			LevelIdx:        r.Meta.LevelIdx,
			LevelDifficulty: r.Meta.LevelDifficulty,
			EconMode:        r.Meta.EconMode,
			TowerMode:       r.Meta.TowerMode,
			Players:         players,
			MaxPlayers:      2,
			HasPassword:     r.Password != "",
			Status:          r.Status,
			FLVer:           r.FLVer,
			ModVer:          r.ModVer,
			ScriptHash:      r.ScriptHash,
		})
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].Code < list[j].Code
	})
	return list
}

