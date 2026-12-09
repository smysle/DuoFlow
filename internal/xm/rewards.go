package xm

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strconv"
)

const maxRewardReqIDs = 4096

// newRewardRequestID mints a fresh claim identifier. Request IDs are never
// reused: a retry of the welfare claim must re-sign with a new ID rather than
// replay a POST whose server-side effect is unknown.
func (c *Client) newRewardRequestID() string {
	c.quotaMu.Lock()
	defer c.quotaMu.Unlock()
	if c.rewardReqIDs == nil {
		c.rewardReqIDs = map[string]struct{}{}
	}
	if len(c.rewardReqIDs) >= maxRewardReqIDs {
		clear(c.rewardReqIDs)
	}
	for {
		id := newUUIDv4()
		if _, dup := c.rewardReqIDs[id]; dup {
			continue
		}
		c.rewardReqIDs[id] = struct{}{}
		return id
	}
}

// claimListenReward collects one free listen-time reward from the lite
// welfare endpoint. The advertisement business fields are left out entirely;
// the official protocol accepts their absence.
func (c *Client) claimListenReward(ctx context.Context, sess Session) error {
	if !sess.LoggedIn() {
		return ErrNeedLogin
	}
	uid, err := strconv.ParseInt(sess.UID, 10, 64)
	if err != nil {
		return fmt.Errorf("xm: account uid %q is not numeric", sess.UID)
	}
	ts := c.now().UnixMilli()
	requestID := c.newRewardRequestID()
	bodyBytes, err := json.Marshal(struct {
		RequestID string `json:"requestId"`
		UID       int64  `json:"uid"`
		Ts        int64  `json:"ts"`
		Signature string `json:"signature"`
		Ticket    string `json:"ticket"`
	}{
		RequestID: requestID,
		UID:       uid,
		Ts:        ts,
		Signature: signRewardClaim(requestID, sess.UID, ts),
		Ticket:    buildTACTicket(sess.UID, sess.DeviceID, tacRewardAttrs(sess.UID), c.now()),
	})
	if err != nil {
		return err
	}

	env, _, err := c.doJSON(ctx, requestSpec{
		Host:        HostM,
		Method:      http.MethodPost,
		Path:        "/lite-earn/ting/welfare/rewardDuration/ts-" + strconv.FormatInt(ts, 10),
		Body:        bodyBytes,
		ContentType: "application/json; charset=utf-8",
		Session:     &sess,
	})
	if err != nil {
		return err
	}
	var result struct {
		Success *bool `json:"success"`
	}
	data := unwrapJSON(env.Data)
	if len(data) > 0 {
		if err := json.Unmarshal(data, &result); err != nil {
			return fmt.Errorf("xm: decode welfare result: %w", err)
		}
	}
	if result.Success == nil || !*result.Success {
		return ErrRewardRejected
	}
	c.invalidateQuota()
	return nil
}
