package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"net"
	"testing"
	"time"
)

func newFuzzClient(hub *Hub, ip string) (*Client, func()) {
	c1, c2 := net.Pipe()
	c := NewClient(c1, hub)
	c.remoteIP = ip
	hub.TryRegisterClient(c)
	cleanup := func() {
		_ = c1.Close()
		_ = c2.Close()
	}
	return c, cleanup
}

// FuzzIncomingMsgDecodeAndDispatch verifies that arbitrary malformed, hostile, or edge-case
// JSON packets never panic during decoding or Hub.HandleMessage dispatch.
func FuzzIncomingMsgDecodeAndDispatch(f *testing.F) {
	seeds := []string{
		`{"t":"PING","ts":123.45}`,
		`{"t":"HELLO","proto":3,"mod_ver":"2.5.12","fl_ver":"8.2.0","name":"Alice"}`,
		`{"t":"HELLO","proto":999}`,
		`{"t":"CREATE_ROOM","name":"Fuzz","room":{"level_idx":101,"heroes":[48,49]}}`,
		`{"t":"CREATE_ROOM","name":"NullRoom","room":null}`,
		`{"t":"UPDATE_ROOM","room":{"name":"Upd","level_idx":42}}`,
		`{"t":"JOIN_ROOM","code":"AAAA","password":"pw"}`,
		`{"t":"SET_GUEST","ready":true,"hero_idx":53,"reinf":"default","level_idx":12,"room_patch":{"input_delay_turns":12,"towers":[1,2,3]}}`,
		`{"t":"START_MATCH","cfg":{"match_id":"m1","level_idx":101,"seed":1,"turn_ticks":0,"input_delay_turns":999999}}`,
		`{"t":"LOAD_DONE","pid":1,"match_id":"m1"}`,
		`{"t":"TURN","turn":-5,"cmds":[]}`,
		`{"t":"TURN","turn":999999,"cmds":[{"op":"build"}]}`,
		`{"t":"TURN","turn":2,"cmds":null}`,
		`{"t":"SYNC_SPEED","speed":99}`,
		`{"t":"SYNC_RESUME"}`,
		`{"t":"MATCH_FLOW","action":"next","level_idx":102}`,
		`{"t":"VOICE","d":"AAAA","l":10}`,
		`{"t":"CHAT","text":"hello\r\n\x00world"}`,
		`{"t":"DESYNC_DIAG","tick":960,"hash":"ABCD","snap":"x=1"}`,
		`{"t":"RECONNECT","code":"ABCD","pid":99,"token":"bad"}`,
		`{"t":"RECONNECT_DONE","tick":100}`,
		`{"t":"RETURN_LOBBY"}`,
		`{"t":"LEAVE_ROOM"}`,
		`{"t":"BUG_REPORT","note":"hi","report":{"format":"kr-mp-report-v1"}}`,
		`{"t":"UNKNOWN_OP"}`,
		`{}`,
		`null`,
		`[]`,
		`{not-valid-json`,
	}
	for _, s := range seeds {
		f.Add([]byte(s))
	}

	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) > 256*1024 {
			return
		}
		var msg IncomingMsg
		if err := json.Unmarshal(data, &msg); err != nil {
			return
		}

		hub := NewHubWithLimits(10, 20, 10, 4, 30*time.Second)
		host, cleanHost := newFuzzClient(hub, "127.0.0.1")
		defer cleanHost()
		guest, cleanGuest := newFuzzClient(hub, "127.0.0.1")
		defer cleanGuest()

		// 1. Dispatch against fresh unconnected client
		hub.HandleMessage(host, &msg)

		// 2. Dispatch inside an active lobby room
		host.lastCreateRoom = time.Time{}
		hub.HandleMessage(host, &IncomingMsg{
			Type: "CREATE_ROOM",
			Name: "FuzzRoom",
			Room: json.RawMessage(`{"name":"FuzzRoom","level_idx":101,"heroes":[53,54]}`),
		})
		if host.roomCode != "" {
			hub.HandleMessage(guest, &IncomingMsg{Type: "JOIN_ROOM", Code: host.roomCode})
			hub.HandleMessage(host, &msg)
			hub.HandleMessage(guest, &msg)
		}

		// 3. Dispatch inside a running match
		if host.roomCode != "" {
			hub.HandleMessage(host, &IncomingMsg{
				Type: "START_MATCH",
				Cfg:  json.RawMessage(`{"match_id":"fz","level_idx":101,"seed":42,"turn_ticks":3,"input_delay_turns":2}`),
			})
			hub.HandleMessage(host, &IncomingMsg{Type: "LOAD_DONE", Pid: 1, MatchID: "fz"})
			hub.HandleMessage(guest, &IncomingMsg{Type: "LOAD_DONE", Pid: 2, MatchID: "fz"})
			hub.HandleMessage(host, &msg)
			hub.HandleMessage(guest, &msg)
			if r := hub.rooms[host.roomCode]; r != nil {
				if r.HistoryBytes > maxRoomHistoryBytes {
					t.Fatalf("HistoryBytes exceeded cap: %d", r.HistoryBytes)
				}
				if len(r.Turns) > maxTurnAheadWindow+2 {
					t.Fatalf("in-flight r.Turns exceeded window bound: %d", len(r.Turns))
				}
			}
		}

		hub.UnregisterClient(guest)
		hub.UnregisterClient(host)
	})
}

// FuzzReadLineLimited verifies bounded line reading never panics and never returns > limit bytes.
func FuzzReadLineLimited(f *testing.F) {
	f.Add([]byte("{\"t\":\"PING\"}\n"), 64)
	f.Add([]byte("no-newline-data"), 8)
	f.Add([]byte("\n\n\n"), 4)
	f.Add([]byte(""), 16)

	f.Fuzz(func(t *testing.T, data []byte, limit int) {
		if limit < 1 {
			limit = 1
		}
		if limit > 8192 {
			limit = 8192
		}
		r := bufio.NewReaderSize(bytes.NewReader(data), 32)
		line, err := readLineLimited(r, limit)
		if err != nil {
			if !errors.Is(err, errFrameTooLarge) && len(line) > limit {
				t.Fatalf("returned %d bytes exceeding limit %d", len(line), limit)
			}
			return
		}
		if len(line) > limit {
			t.Fatalf("returned %d bytes exceeding limit %d", len(line), limit)
		}
	})
}

// FuzzGuestRoomPatch ensures arbitrary JSON patches never panic and never overwrite forbidden keys.
func FuzzGuestRoomPatch(f *testing.F) {
	f.Add([]byte(`{"input_delay_turns":9,"cataclysm":"evil","name":"hacked","towers":[1,59,0,-1]}`), []byte(`{"mode":"custom"}`))
	f.Add([]byte(`null`), []byte(`null`))
	f.Add([]byte(`{"hero_skills_p2":[]}`), []byte(`{bad`))

	f.Fuzz(func(t *testing.T, patchRaw []byte, skillsRaw []byte) {
		roomMap := map[string]any{
			"name":              "KeepName",
			"cataclysm":         "fireball_g6",
			"input_delay_turns": 2,
		}
		applyGuestRoomPatch(roomMap, json.RawMessage(patchRaw), json.RawMessage(skillsRaw))
		if roomMap["name"] != "KeepName" || roomMap["cataclysm"] != "fireball_g6" {
			t.Fatalf("forbidden room keys overwritten: name=%#v cataclysm=%#v", roomMap["name"], roomMap["cataclysm"])
		}
		if d, ok := roomMap["input_delay_turns"].(int); ok {
			switch d {
			case 2, 3, 4, 6, 9, 12:
			default:
				t.Fatalf("invalid input_delay_turns accepted: %d", d)
			}
		}
	})
}
