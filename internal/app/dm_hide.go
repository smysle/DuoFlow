package app

import (
	"maps"
	"slices"
	"time"

	"douyin/internal/dy"
)

// hiddenDMs maps a Douyin sec_uid and conversation ID to a Unix millisecond.
// Settings snapshots share these maps with the background writer. Replace the
// outer map and only the changed account's entries on each edit.
type hiddenDMs map[string]map[string]int64

func (a *app) setHiddenDMs(account string, entries map[string]int64) {
	next := maps.Clone(a.hiddenDMs)
	if len(entries) == 0 {
		delete(next, account)
	} else {
		if next == nil {
			next = make(hiddenDMs)
		}
		next[account] = entries
	}
	a.hiddenDMs = next
	a.saveSettings()
}

func lastDMTime(ch dy.Chat) int64 {
	if len(ch.Msgs) == 0 {
		return 0
	}
	return ch.Msgs[len(ch.Msgs)-1].Time.UnixMilli()
}

func (a *app) hideDM(account string, ch dy.Chat) {
	if account == "" || ch.ID == "" {
		return
	}
	hidden := maps.Clone(a.hiddenDMs[account])
	if hidden == nil {
		hidden = make(map[string]int64)
	}
	hidden[ch.ID] = max(time.Now().UnixMilli(), lastDMTime(ch))
	a.setHiddenDMs(account, hidden)
}

func (a *app) unhideNewDMs(account string, chats []dy.Chat) {
	hidden := a.hiddenDMs[account]
	if len(hidden) == 0 {
		return
	}
	var next map[string]int64
	for _, ch := range chats {
		if at, ok := hidden[ch.ID]; ok && lastDMTime(ch) > at {
			if next == nil {
				next = maps.Clone(hidden)
			}
			delete(next, ch.ID)
		}
	}
	if next != nil {
		a.setHiddenDMs(account, next)
	}
}

func (a *app) refreshDMs(d *dms) {
	client, fetch := a.c, a.fetchDMs
	if fetch == nil && client != nil {
		fetch = client.Chats
	}
	if a.acctBusy || fetch == nil || !d.sync.start() {
		return
	}
	gen, account := a.acctGen, d.account
	go func() {
		chats, err := fetch()
		// On cold start the profile may still be waiting for the following list.
		// Resolve the owner before showing any potentially hidden rows.
		if account == "" && client != nil && len(chats) > 0 {
			me, lookupErr := client.Self()
			if lookupErr != nil {
				chats, err = nil, lookupErr
			}
			account = me.ID
		}
		a.post(func() {
			d.sync.busy = false
			if a.dms != d || gen != a.acctGen {
				return
			}
			if a.acctBusy {
				d.sync.at = time.Time{}
				return
			}
			if account != "" {
				if a.me.ID != "" && account != a.me.ID {
					a.dms = nil
					return
				}
				d.account = account
			}
			d.loading, d.msg = false, ""
			if err != nil {
				d.msg = err.Error()
				if len(chats) == 0 {
					return // keep the previous list on a failed poll
				}
			}
			a.unhideNewDMs(d.account, chats)
			// A chat opened during a poll keeps its draft and local replies,
			// even if the server reordered or omitted it in this batch.
			if d.open >= 0 && d.open < len(d.chats) {
				current := d.chats[d.open]
				d.open = slices.IndexFunc(chats, func(ch dy.Chat) bool { return ch.ID == current.ID })
				if d.open < 0 {
					d.open = len(chats)
					chats = append(chats, current)
				} else if lastDMTime(current) > lastDMTime(chats[d.open]) {
					chats[d.open] = current
				}
			}
			d.chats = chats
		})
	}()
}
