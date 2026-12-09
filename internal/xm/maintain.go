package xm

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"time"
)

// MaintainReport summarizes one daily maintenance pass.
type MaintainReport struct {
	// Skipped is true when a pass already ran today for this account.
	Skipped bool
	// BalanceBefore/After are the listen-time seconds around the top-up.
	BalanceBefore int
	BalanceAfter  int
	// ToppedUp is true when at least one listen-time reward was claimed.
	ToppedUp bool
}

type maintainState struct {
	Day    string `json:"day"`
	UID    string `json:"uid"`
	After  int    `json:"after"`
	At     int64  `json:"at"`
	Reason string `json:"reason,omitempty"`
}

func (c *Client) maintainPath() string {
	if c.profileDir == "" {
		return ""
	}
	return filepath.Join(c.profileDir, "ximalaya-maintain.json")
}

func sameDay(a, b time.Time) bool {
	ay, am, ad := a.Local().Date()
	by, bm, bd := b.Local().Date()
	return ay == by && am == bm && ad == bd
}

// maintainDue reports whether a daily maintenance pass is still owed for the
// given account. Exported through Service as MaintainDue so UI layers can
// cheaply avoid spawning a worker for no-op days.
func (c *Client) MaintainDue() bool {
	sess := c.CurrentSession()
	if !sess.LoggedIn() {
		return false
	}
	path := c.maintainPath()
	if path == "" {
		return true
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return true
	}
	var st maintainState
	if json.Unmarshal(raw, &st) != nil {
		return true
	}
	if st.UID != sess.UID || st.Day == "" {
		return true
	}
	parsed, err := time.ParseInLocation("2006-01-02", st.Day, time.Local)
	return err != nil || !sameDay(parsed, c.now())
}

func (c *Client) writeMaintainState(sess Session, after int, reason string) {
	path := c.maintainPath()
	if path == "" {
		return
	}
	now := c.now()
	st := maintainState{
		Day:    now.Local().Format("2006-01-02"),
		UID:    sess.UID,
		After:  after,
		At:     now.Unix(),
		Reason: reason,
	}
	raw, err := json.MarshalIndent(st, "", "  ")
	if err == nil {
		_ = writeAtomic0600(path, raw)
	}
}

// Maintain runs the once-per-day listen-time upkeep: query the balance and,
// when it sits below the target, top it up with free listen-time reward
// claims. It is a no-op after the first pass of the day per account, so
// callers may fire it freely at startup or first playback.
//
// The pass is best-effort by design: transient network failures do not write
// the day marker, so the next startup retries instead of skipping a day. A
// hard reward rejection (ErrRewardRejected) does mark the day — retrying
// every launch would hammer an endpoint that already said no.
func (c *Client) Maintain(ctx context.Context) (MaintainReport, error) {
	sess := c.CurrentSession()
	if !sess.LoggedIn() {
		return MaintainReport{Skipped: true}, ErrNeedLogin
	}
	if !c.MaintainDue() {
		return MaintainReport{Skipped: true}, nil
	}
	quota, err := c.ensureQuota(ctx, sess)
	rep := MaintainReport{
		BalanceBefore: quota.RemainingSeconds,
		BalanceAfter:  quota.RemainingSeconds,
		ToppedUp:      quota.RemainingSeconds >= listenLowWatermark,
	}
	switch {
	case err == nil:
		c.writeMaintainState(sess, quota.RemainingSeconds, "")
		return rep, nil
	case errors.Is(err, ErrRewardRejected):
		// The server refuses to hand out more listen time today; do not retry
		// until tomorrow.
		c.writeMaintainState(sess, quota.RemainingSeconds, "reward_rejected")
		return rep, err
	default:
		// Transient failure: leave the day unmarked so the next launch retries.
		return rep, err
	}
}
