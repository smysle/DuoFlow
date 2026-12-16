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
	found := false
	for _, m := range builtinModes {
		if m == ModeWeread {
			found = true
		}
	}
	if !found {
		t.Fatal("ModeWeread missing from builtinModes")
	}
	if constructors[ModeWeread] == nil {
		t.Fatal("constructor not registered")
	}
}
