package core

import (
	"context"
	"testing"
	"time"

	"github.com/coder/websocket/wsjson"
)

func TestBridgeReplacementReleasesOldRequests(t *testing.T) {
	c := startCore(t, Config{})
	const path = "/api/v1/native/bridge"
	old := dialWS(t, c, path)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for !c.env.bridge.Connected() && ctx.Err() == nil {
		time.Sleep(10 * time.Millisecond)
	}
	result := make(chan error, 1)
	go func() {
		_, err := c.env.bridge.Call(ctx, "webview.eval", nil)
		result <- err
	}()
	var req bridgeRequest
	if err := wsjson.Read(ctx, old, &req); err != nil {
		t.Fatal(err)
	}
	old.CloseRead(ctx)
	dialWS(t, c, path)
	select {
	case err := <-result:
		if err == nil || err.Error() != errNoBridge.Error() {
			t.Fatalf("替换连接后旧请求返回 %v", err)
		}
	case <-ctx.Done():
		t.Fatal("替换连接后旧请求仍在等待")
	}
}
