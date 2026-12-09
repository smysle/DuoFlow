package xm

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"time"
)

const (
	quotaCacheTTL      = 30 * time.Second
	listenLowWatermark = 120
	listenTargetSec    = 7200
	maxListenClaims    = 32
)

// Quota is the lite listen-time balance: seconds of paid content a non-VIP
// account may still consume. A newly provisioned device (NewDevice) is
// unlimited until the server ages it out.
type Quota struct {
	RemainingSeconds int
	NewDevice        bool
	CheckedAt        time.Time
}

func (c *Client) invalidateQuota() {
	c.quotaMu.Lock()
	c.quotaCached = nil
	c.quotaUID = ""
	c.quotaMu.Unlock()
}

// cachedQuota serves the account's quota from the 30 second cache when
// possible, falling back to a fresh config query.
func (c *Client) cachedQuota(ctx context.Context, sess Session) (Quota, error) {
	c.quotaMu.Lock()
	cached := c.quotaCached
	uid := c.quotaUID
	c.quotaMu.Unlock()
	if cached != nil && uid == sess.UID && c.now().Sub(cached.CheckedAt) < quotaCacheTTL {
		return *cached, nil
	}
	q, err := c.queryQuota(ctx, sess)
	if err != nil {
		return Quota{}, err
	}
	c.quotaMu.Lock()
	fresh := q
	c.quotaCached = &fresh
	c.quotaUID = sess.UID
	c.quotaMu.Unlock()
	return q, nil
}

// Quota reports the account's lite listen-time balance, cached for 30 seconds.
func (c *Client) Quota(ctx context.Context) (Quota, error) {
	sess := c.CurrentSession()
	if !sess.LoggedIn() {
		return Quota{}, ErrNeedLogin
	}
	return c.cachedQuota(ctx, sess)
}

// ReportListen debits consumed listen seconds. Signed-out playback never
// consumes quota, so it is a no-op rather than an error.
func (c *Client) ReportListen(ctx context.Context, seconds int) error {
	sess := c.CurrentSession()
	if !sess.LoggedIn() {
		return nil
	}
	_, err := c.debitListen(ctx, sess, seconds)
	return err
}

func (c *Client) queryQuota(ctx context.Context, sess Session) (Quota, error) {
	return c.postListenActivity(ctx, sess, "config", 0)
}

func (c *Client) debitListen(ctx context.Context, sess Session, seconds int) (Quota, error) {
	if seconds < 1 {
		return Quota{}, fmt.Errorf("xm: listen debit must be positive seconds, got %d", seconds)
	}
	q, err := c.postListenActivity(ctx, sess, "report", seconds)
	if err != nil {
		return Quota{}, err
	}
	c.invalidateQuota()
	return q, nil
}

// postListenActivity implements XMPlus's _activity: the lite config/report
// endpoints share one JSON encoding and the same encrypted response fields.
// XMPlus posts JSON here (its form flag only covers comments/history);
// form-encoding would also mangle the deviceId, which itself contains '&'
// separators in the lite cookie format.
func (c *Client) postListenActivity(ctx context.Context, sess Session, name string, seconds int) (Quota, error) {
	if !sess.LoggedIn() {
		return Quota{}, ErrNeedLogin
	}
	params := map[string]string{
		"deviceId":  sess.DeviceID,
		"timestamp": strconv.FormatInt(c.now().UnixMilli(), 10),
		"uid":       sess.UID,
	}
	if seconds > 0 {
		params["duration"] = strconv.Itoa(seconds)
	}
	signature := signActivityParams(params)
	delete(params, "uid")
	params["signature"] = signature

	body, err := json.Marshal(params)
	if err != nil {
		return Quota{}, err
	}
	env, _, err := c.doJSON(ctx, requestSpec{
		Host:        HostMobile,
		Method:      http.MethodPost,
		Path:        "/lite-mobile/audi/func/v1/" + name,
		Body:        body,
		ContentType: "application/json; charset=utf-8",
		Session:     &sess,
	})
	if err != nil {
		return Quota{}, err
	}

	data := bytes.TrimSpace(env.Data)
	if len(data) == 0 || data[0] != '{' {
		return Quota{}, errors.New("xm: listen time response missing data object")
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return Quota{}, fmt.Errorf("xm: decode listen time data: %w", err)
	}

	decode := func(field string) (string, error) {
		var enc string
		if raw, ok := fields[field]; ok {
			_ = json.Unmarshal(raw, &enc)
		}
		value, ok := decryptQuotaCipher(enc, c.now())
		if !ok {
			return "", fmt.Errorf("xm: listen time field %q missing or expired", field)
		}
		return value, nil
	}

	// report responses carry no newDevice flag; keep the cached knowledge.
	c.quotaMu.Lock()
	newDevice := c.quotaCached != nil && c.quotaCached.NewDevice
	c.quotaMu.Unlock()
	if name == "config" {
		flag, err := decode("newDevice")
		if err != nil {
			return Quota{}, err
		}
		if flag != "true" && flag != "false" {
			return Quota{}, fmt.Errorf("xm: invalid newDevice value %q", flag)
		}
		newDevice = flag == "true"
	}

	remaining := 0
	_, hasDuration := fields["availableListenDuration"]
	if !(newDevice && !hasDuration) {
		raw, err := decode("availableListenDuration")
		if err != nil {
			return Quota{}, err
		}
		remaining, err = strconv.Atoi(raw)
		if err != nil || remaining < 0 {
			return Quota{}, fmt.Errorf("xm: invalid listen time balance %q", raw)
		}
	}
	return Quota{RemainingSeconds: remaining, NewDevice: newDevice, CheckedAt: c.now()}, nil
}

// ensureQuota tops the balance up by claiming free listen-time rewards once
// it drops below the low watermark, mirroring XMPlus's refresh loop: claims
// repeat until the balance reaches listenTargetSec, at most maxListenClaims
// times, stopping as soon as a claim fails to grow the balance. The final
// quota is returned even when still insufficient; the caller decides whether
// that is an error.
func (c *Client) ensureQuota(ctx context.Context, sess Session) (Quota, error) {
	quota, err := c.cachedQuota(ctx, sess)
	if err != nil {
		return Quota{}, err
	}
	if quota.RemainingSeconds >= listenLowWatermark {
		return quota, nil
	}
	for claims := 0; quota.RemainingSeconds < listenTargetSec && claims < maxListenClaims; claims++ {
		previous := quota.RemainingSeconds
		if err := c.claimListenReward(ctx, sess); err != nil {
			return quota, err
		}
		next, err := c.queryQuota(ctx, sess)
		if err != nil {
			return quota, err
		}
		quota = next
		if quota.RemainingSeconds <= previous {
			break
		}
	}
	return quota, nil
}
