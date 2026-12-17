// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

package core

import (
	"context"
	"testing"

	"douyin/internal/weread"
)

func TestWereadImportAuthRejectsGarbage(t *testing.T) {
	wm := &wereadMode{}
	cl, err := weread.NewClient(weread.Options{})
	if err != nil {
		t.Fatal(err)
	}
	wm.client = cl
	if _, err := wm.ImportAuth(context.Background(), []byte(`{"cookie":"foo=bar"}`)); err == nil {
		t.Fatal("want error for cookie without wr_vid")
	}
}

func TestWereadChannelsShelfFirst(t *testing.T) {
	wm := &wereadMode{}
	tabs, err := wm.Channels(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(tabs) < 2 || tabs[0].ID != wrChShelf {
		t.Fatalf("tabs = %+v", tabs)
	}
}

func TestWereadModeRegistered(t *testing.T) {
	c := startCore(t, Config{})
	mode, err := c.modeLocked(ModeWeread)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := mode.(*pluginMode); !ok {
		t.Fatalf("新安装应使用微信读书插件，实际是 %T", mode)
	}
	tabs, err := mode.Channels(t.Context())
	if err != nil || len(tabs) < 1 || tabs[0].ID != wrChShelf || tabs[0].Kind != "shelves" {
		t.Fatalf("插件书架入口异常 %v %v", tabs, err)
	}
}
