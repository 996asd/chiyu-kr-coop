package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	maxFrameBytes           = 4 * 1024 * 1024  // Hard 4 MB upper bound per JSON line (anti-OOM)
	maxMsgsPerSec           = 200              // Per-client message rate limit (ample for 60Hz turns + voice + ping)
	clientReadTimeout       = 30 * time.Second // Tightened from 60s to 30s (safely covers client 22s weak-net watchdog)
	clientWriteTimeout      = 15 * time.Second
	maxWriteCoalesce        = 16 * 1024        // 16 KB application-layer TCP write coalescing cap
	httpReadHeaderTimeout   = 5 * time.Second
	httpReadTimeout         = 10 * time.Second
	httpWriteTimeout        = 15 * time.Second
	httpIdleTimeout         = 60 * time.Second
	gracefulShutdownTimeout = 5 * time.Second
)

var errFrameTooLarge = errors.New("frame exceeds maximum size")

// readLineLimited reads a single '\n'-terminated frame while strictly bounding memory to limit bytes.
// Unlike bufio.Reader.ReadBytes('\n'), an attacker sending gigabytes without '\n' is rejected immediately.
func readLineLimited(r *bufio.Reader, limit int) ([]byte, error) {
	var out []byte
	for {
		frag, err := r.ReadSlice('\n')
		if len(out)+len(frag) > limit {
			return nil, errFrameTooLarge
		}
		if err == nil {
			if len(out) == 0 {
				cp := make([]byte, len(frag))
				copy(cp, frag)
				return cp, nil
			}
			return append(out, frag...), nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			out = append(out, frag...)
			continue
		}
		if len(frag) > 0 {
			out = append(out, frag...)
		}
		return out, err
	}
}

func extractRemoteIP(addr net.Addr) string {
	if addr == nil {
		return ""
	}
	host, _, err := net.SplitHostPort(addr.String())
	if err != nil {
		return addr.String()
	}
	return host
}

func isLoopbackIP(ipStr string) bool {
	ip := net.ParseIP(ipStr)
	return ip != nil && ip.IsLoopback()
}

type outboundFrame struct {
	raw     []byte
	payload any
}

func (f outboundFrame) encode() ([]byte, error) {
	if len(f.raw) > 0 {
		return f.raw, nil
	}
	if f.payload == nil {
		return nil, nil
	}
	return encodeLine(f.payload)
}

type Client struct {
	id              int64
	remoteIP        string
	conn            net.Conn
	hub             *Hub
	sendCh          chan outboundFrame
	done            chan struct{}
	closeOnce       sync.Once
	connectedAt     time.Time
	helloDone       atomic.Bool
	name            string
	modVer          string
	flVer           string
	scriptHash      string
	tickLen         float64
	roomCode        string
	pid             int
	msgWindowStart  time.Time
	msgWindowCount  int
	chatWindowStart time.Time
	chatWindowCount int
	lastCreateRoom  time.Time
}

func NewClient(conn net.Conn, hub *Hub) *Client {
	var rip string
	if conn != nil {
		rip = extractRemoteIP(conn.RemoteAddr())
	}
	return &Client{
		remoteIP:    rip,
		conn:        conn,
		hub:         hub,
		sendCh:      make(chan outboundFrame, 256),
		done:        make(chan struct{}),
		connectedAt: time.Now(),
	}
}

func (c *Client) tryEnqueue(f outboundFrame) bool {
	if len(f.raw) == 0 && f.payload == nil {
		return true
	}
	select {
	case <-c.done:
		return true
	default:
	}
	select {
	case <-c.done:
		return true
	case c.sendCh <- f:
		return true
	default:
		if c.hub != nil {
			c.hub.metricSlowDrops.Add(1)
		}
		log.Printf("[CLIENT %d] send buffer full; dropping slow client", c.id)
		return false
	}
}

func (c *Client) tryEnqueueDropIfBusy(f outboundFrame) {
	if len(f.raw) == 0 && f.payload == nil {
		return
	}
	if len(c.sendCh) >= cap(c.sendCh)/2 {
		if c.hub != nil {
			c.hub.metricVoiceDrops.Add(1)
		}
		return
	}
	select {
	case <-c.done:
		return
	case c.sendCh <- f:
	default:
		if c.hub != nil {
			c.hub.metricVoiceDrops.Add(1)
		}
	}
}

func (c *Client) SendRaw(line []byte) {
	if len(line) == 0 {
		return
	}
	if !c.tryEnqueue(outboundFrame{raw: line}) {
		c.Close()
	}
}

func (c *Client) Send(v any) {
	if v == nil {
		return
	}
	if !c.tryEnqueue(outboundFrame{payload: v}) {
		c.Close()
	}
}

// SendRawDropIfBusy queues pre-encoded ephemeral frames (such as live voice) only when buffer headroom exists,
// guaranteeing voice traffic can NEVER congest or disconnect 60Hz lockstep match frames.
func (c *Client) SendRawDropIfBusy(line []byte) {
	if len(line) == 0 {
		return
	}
	c.tryEnqueueDropIfBusy(outboundFrame{raw: line})
}

func (c *Client) SendDropIfBusy(v any) {
	if v == nil {
		return
	}
	c.tryEnqueueDropIfBusy(outboundFrame{payload: v})
}

func (c *Client) encodeFrame(f outboundFrame) []byte {
	line, err := f.encode()
	if err != nil {
		log.Printf("[CLIENT %d] encode error: %v", c.id, err)
		return nil
	}
	return line
}

func (c *Client) Close() {
	c.closeOnce.Do(func() {
		close(c.done)
		if c.conn != nil {
			_ = c.conn.Close()
		}
	})
}

func (c *Client) writeLoop() {
	var batch []byte
	var pending []byte
	for {
		select {
		case <-c.done:
			return
		default:
		}
		var first []byte
		if pending != nil {
			first = pending
			pending = nil
		} else {
			select {
			case <-c.done:
				return
			case f := <-c.sendCh:
				first = c.encodeFrame(f)
				if len(first) == 0 {
					continue
				}
			}
		}

		// Large frame (>= 16 KB) or single ready frame: write directly with zero extra copy.
		if len(first) >= maxWriteCoalesce {
			_ = c.conn.SetWriteDeadline(time.Now().Add(clientWriteTimeout))
			if _, err := c.conn.Write(first); err != nil {
				c.Close()
				return
			}
			continue
		}
		var second []byte
		for len(second) == 0 {
			select {
			case f := <-c.sendCh:
				second = c.encodeFrame(f)
			default:
				goto writeFirstOnly
			}
		}

		// Coalesce multiple queued short frames into one <= 16 KB TCP Write syscall (TCP_NODELAY + Write Coalescing).
		batch = append(batch[:0], first...)
		if len(batch)+len(second) <= maxWriteCoalesce {
			batch = append(batch, second...)
			for len(batch) < maxWriteCoalesce {
				select {
				case f := <-c.sendCh:
					next := c.encodeFrame(f)
					if len(next) == 0 {
						continue
					}
					if len(batch)+len(next) <= maxWriteCoalesce {
						batch = append(batch, next...)
					} else {
						pending = next
						goto flushBatch
					}
				default:
					goto flushBatch
				}
			}
		} else {
			pending = second
		}
	flushBatch:
		_ = c.conn.SetWriteDeadline(time.Now().Add(clientWriteTimeout))
		if _, err := c.conn.Write(batch); err != nil {
			c.Close()
			return
		}
		continue
	writeFirstOnly:
		_ = c.conn.SetWriteDeadline(time.Now().Add(clientWriteTimeout))
		if _, err := c.conn.Write(first); err != nil {
			c.Close()
			return
		}
	}
}

func (c *Client) readLoop() {
	defer func() {
		if c.hub != nil {
			c.hub.UnregisterClient(c)
		}
		c.Close()
	}()

	if c.connectedAt.IsZero() {
		c.connectedAt = time.Now()
	}
	preHelloTimeout := defaultPreHelloTimeout
	if c.hub != nil {
		preHelloTimeout = c.hub.getPreHelloTimeout()
	}
	helloDeadline := c.connectedAt.Add(preHelloTimeout)

	// Allow large START_MATCH / slot_snapshot / RECONNECT_STATE payloads up to 4 MB per line (strictly bounded)
	reader := bufio.NewReaderSize(c.conn, 64*1024)
	for {
		if !c.helloDone.Load() {
			if !time.Now().Before(helloDeadline) {
				if c.hub != nil {
					c.hub.metricPreHelloTimeouts.Add(1)
				}
				log.Printf("[CLIENT %d] pre-HELLO handshake timeout (%v) from %s; disconnecting", c.id, preHelloTimeout, c.remoteIP)
				return
			}
			_ = c.conn.SetReadDeadline(helloDeadline)
		} else {
			_ = c.conn.SetReadDeadline(time.Now().Add(clientReadTimeout))
		}
		line, err := readLineLimited(reader, maxFrameBytes)
		if err != nil {
			if !c.helloDone.Load() {
				var ne net.Error
				if errors.As(err, &ne) && ne.Timeout() {
					if c.hub != nil {
						c.hub.metricPreHelloTimeouts.Add(1)
					}
					log.Printf("[CLIENT %d] pre-HELLO handshake timeout (%v) from %s; disconnecting", c.id, preHelloTimeout, c.remoteIP)
					return
				}
			}
			if errors.Is(err, errFrameTooLarge) {
				log.Printf("[CLIENT %d] oversized frame (>%d bytes) from %s; disconnecting", c.id, maxFrameBytes, c.remoteIP)
			} else if err != io.EOF {
				log.Printf("[CLIENT %d] read closed: %v", c.id, err)
			}
			return
		}

		now := time.Now()
		if c.msgWindowStart.IsZero() || now.Sub(c.msgWindowStart) >= time.Second {
			c.msgWindowStart = now
			c.msgWindowCount = 1
		} else {
			c.msgWindowCount++
			if c.msgWindowCount > maxMsgsPerSec {
				log.Printf("[CLIENT %d] rate limit exceeded (%d msgs/s) from %s; disconnecting", c.id, c.msgWindowCount, c.remoteIP)
				return
			}
		}

		var msg IncomingMsg
		if err := json.Unmarshal(line, &msg); err != nil {
			log.Printf("[CLIENT %d] malformed JSON: %v", c.id, err)
			c.Send(map[string]any{"t": "ERROR", "msg": "Malformed JSON packet"})
			continue
		}
		c.hub.HandleMessage(c, &msg)
	}
}

func newHTTPServer(addr string, hub *Hub, reportStore *ReportStore) *http.Server {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(hub.Stats())
	})
	if reportStore != nil && reportStore.Enabled() {
		reportStore.RegisterHTTP(mux)
	}
	return &http.Server{
		Addr:              addr,
		Handler:           mux,
		ReadHeaderTimeout: httpReadHeaderTimeout,
		ReadTimeout:       httpReadTimeout,
		WriteTimeout:      httpWriteTimeout,
		IdleTimeout:       httpIdleTimeout,
	}
}

func main() {
	addr := flag.String("addr", ":17780", "TCP listen address for KR-MP clients")
	httpAddr := flag.String("http", "", "Optional HTTP status endpoint (e.g. 127.0.0.1:17781)")
	graceSec := flag.Int("grace", 300, "Reconnect grace period in seconds for dropped matches")
	maxRooms := flag.Int("max-rooms", 200, "Maximum concurrent rooms")
	maxConns := flag.Int("max-conns", 500, "Maximum concurrent TCP client connections")
	maxPerIP := flag.Int("max-per-ip", 16, "Maximum concurrent TCP connections per non-loopback IP")
	maxRoomsPerIP := flag.Int("max-rooms-per-ip", 4, "Maximum concurrent rooms per non-loopback IP")
	reportDir := flag.String("report-dir", "reports", "Directory to persist opt-in player bug reports (empty disables)")
	reportMaxFiles := flag.Int("report-max-files", defaultReportMaxFiles, "Maximum rolling bug report files retained on disk")
	reportMaxBytes := flag.Int("report-max-bytes", defaultReportMaxBytes, "Maximum bytes accepted per bug report upload")
	reportRateHour := flag.Int("report-rate-hour", defaultReportMaxPerHour, "Maximum bug report uploads per non-loopback IP per hour")
	reportAdminToken := flag.String("report-admin-token", "", "Optional Bearer/?token= for remote HTTP /reports access (loopback always allowed)")
	flag.Parse()

	hub := NewHubWithLimits(*maxRooms, *maxConns, *maxPerIP, *maxRoomsPerIP, time.Duration(*graceSec)*time.Second)
	reportStore, rErr := NewReportStore(ReportStoreConfig{
		Dir:        *reportDir,
		MaxFiles:   *reportMaxFiles,
		MaxBytes:   *reportMaxBytes,
		MaxPerHour: *reportRateHour,
		AdminToken: *reportAdminToken,
	})
	if rErr != nil {
		log.Printf("[KR-MP SERVER] Warning: failed to initialize report store (%v); cloud bug reports disabled", rErr)
	} else {
		hub.SetReportStore(reportStore)
	}

	stopJanitor := make(chan struct{})
	go hub.RunJanitor(stopJanitor)

	var httpSrv *http.Server
	if *httpAddr != "" {
		httpSrv = newHTTPServer(*httpAddr, hub, reportStore)
		go func() {
			log.Printf("[KR-MP SERVER] HTTP status listening on %s (/health, /reports)", *httpAddr)
			if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
				log.Printf("[KR-MP SERVER] HTTP error: %v", err)
			}
		}()
	}

	ln, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatalf("[KR-MP SERVER] Failed to listen on %s: %v", *addr, err)
	}
	defer ln.Close()

	log.Printf("=== KR-MP Public Lobby & Frame-Relay Server v%s (proto=%d) ===", ServerVersion, ProtocolVer)
	log.Printf("[KR-MP SERVER] Listening on TCP %s | Reconnect Grace: %ds | Max Rooms: %d | Reports: %v (dir=%s max=%d)",
		*addr, *graceSec, *maxRooms, hub.ReportsEnabled(), *reportDir, *reportMaxFiles)

	// 5-second graceful shutdown via signal.NotifyContext (SIGINT / SIGTERM).
	// Signal goroutine only stops the janitor and unblocks ln.Accept(); all client draining
	// runs synchronously after the accept loop exits so TryRegisterClient / clientWG.Add never race with CloseAllClients / clientWG.Wait.
	ctx, stopSignals := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stopSignals()

	var clientWG sync.WaitGroup
	go func() {
		<-ctx.Done()
		log.Printf("[KR-MP SERVER] Graceful shutdown requested (timeout=%v)...", gracefulShutdownTimeout)
		close(stopJanitor)
		_ = ln.Close()
	}()

acceptLoop:
	for {
		conn, err := ln.Accept()
		if err != nil {
			select {
			case <-ctx.Done():
				break acceptLoop
			default:
				log.Printf("[KR-MP SERVER] Accept error: %v", err)
				continue
			}
		}
		if ctx.Err() != nil {
			_ = conn.Close()
			break acceptLoop
		}
		if tc, ok := conn.(*net.TCPConn); ok {
			_ = tc.SetNoDelay(true)
			_ = tc.SetKeepAlive(true)
			_ = tc.SetKeepAlivePeriod(20 * time.Second)
		}
		client := NewClient(conn, hub)
		id, rejectReason := hub.TryRegisterClient(client)
		if rejectReason != "" {
			log.Printf("[LIMIT] Rejected connection from %s: %s", conn.RemoteAddr(), rejectReason)
			_ = conn.Close()
			continue
		}
		log.Printf("[CLIENT %d] Connected from %s", id, conn.RemoteAddr())
		clientWG.Add(2)
		go func() {
			defer clientWG.Done()
			client.writeLoop()
		}()
		go func() {
			defer clientWG.Done()
			client.readLoop()
		}()
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), gracefulShutdownTimeout)
	defer cancel()

	// Broadcast gentle shutdown notice so clients display a clear maintenance message instead of sudden drop
	if notified := hub.BroadcastShutdown("服务器正在维护重启，请稍后重新连接。"); len(notified) > 0 {
		select {
		case <-time.After(200 * time.Millisecond):
		case <-shutdownCtx.Done():
		}
	}
	hub.CloseAllClients()

	if httpSrv != nil {
		if err := httpSrv.Shutdown(shutdownCtx); err != nil {
			log.Printf("[KR-MP SERVER] HTTP graceful shutdown error: %v", err)
		}
	}

	allClosed := make(chan struct{})
	go func() {
		clientWG.Wait()
		close(allClosed)
	}()
	select {
	case <-allClosed:
		log.Printf("[KR-MP SERVER] All client loops drained cleanly.")
	case <-shutdownCtx.Done():
		log.Printf("[KR-MP SERVER] Graceful shutdown timeout reached; forcing exit.")
	}
}
