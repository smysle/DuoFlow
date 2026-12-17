package core

import (
	"context"
	"encoding/json"
	"errors"
	"strconv"
	"sync"
	"sync/atomic"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

// bridge is WS /api/v1/native/bridge: the Android app connects, and the core
// asks it for what only Android has (its WebView), each request answered by
// the reply of the same id. One app connects at a time; a new connection
// replaces the old.
type bridge struct {
	mu      sync.Mutex
	conn    *websocket.Conn
	pending map[string]chan bridgeReply
	seq     atomic.Int64
}

var errNoBridge = errors.New("电视端原生能力未连接")

// Connected tells whether the app's bridge is up.
func (b *bridge) Connected() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.conn != nil
}

func (b *bridge) failPendingLocked() {
	for id, ch := range b.pending {
		ch <- bridgeReply{ID: id, Error: errNoBridge.Error()}
		delete(b.pending, id)
	}
}

// serve runs one connection until it closes.
func (b *bridge) serve(ctx context.Context, c *websocket.Conn) {
	c.SetReadLimit(16 << 20)
	b.mu.Lock()
	old := b.conn
	// 新连接不会回答旧连接上的请求，换线时及时唤醒旧调用方。
	if old != nil {
		b.failPendingLocked()
	}
	b.conn = c
	if b.pending == nil {
		b.pending = map[string]chan bridgeReply{}
	}
	b.mu.Unlock()
	if old != nil {
		old.Close(websocket.StatusGoingAway, "replaced")
	}
	defer func() {
		b.mu.Lock()
		if b.conn == c {
			b.conn = nil
			b.failPendingLocked()
		}
		b.mu.Unlock()
		c.Close(websocket.StatusNormalClosure, "")
	}()
	for {
		var r bridgeReply
		if err := wsjson.Read(ctx, c, &r); err != nil {
			return
		}
		b.mu.Lock()
		if b.conn != c {
			b.mu.Unlock()
			return
		}
		ch := b.pending[r.ID]
		delete(b.pending, r.ID)
		b.mu.Unlock()
		if ch != nil {
			ch <- r
		}
	}
}

// Call sends method with params and waits for its reply's result.
func (b *bridge) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := "req-" + strconv.FormatInt(b.seq.Add(1), 10)
	ch := make(chan bridgeReply, 1)
	b.mu.Lock()
	c := b.conn
	if c == nil {
		b.mu.Unlock()
		return nil, errNoBridge
	}
	b.pending[id] = ch
	b.mu.Unlock()
	drop := func() {
		b.mu.Lock()
		delete(b.pending, id)
		b.mu.Unlock()
	}
	if err := wsjson.Write(ctx, c, bridgeRequest{ID: id, Method: method, Params: params}); err != nil {
		drop()
		return nil, err
	}
	select {
	case r := <-ch:
		if r.Error != "" {
			return nil, errors.New(r.Error)
		}
		return r.Result, nil
	case <-ctx.Done():
		drop()
		return nil, ctx.Err()
	}
}
