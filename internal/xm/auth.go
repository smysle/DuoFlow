package xm

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

func (c *Client) putQRJar(qrID string, jar http.CookieJar) {
	if qrID == "" || jar == nil {
		return
	}
	now := c.now()
	c.qrMu.Lock()
	defer c.qrMu.Unlock()
	for id, att := range c.qrSessions {
		if now.Sub(att.createdAt) > qrJarTTL {
			delete(c.qrSessions, id)
		}
	}
	if len(c.qrSessions) >= maxQRJars {
		var oldestID string
		var oldestAt time.Time
		for id, att := range c.qrSessions {
			if oldestID == "" || att.createdAt.Before(oldestAt) {
				oldestID, oldestAt = id, att.createdAt
			}
		}
		if oldestID != "" {
			delete(c.qrSessions, oldestID)
		}
	}
	c.qrSessions[qrID] = qrAttempt{jar: jar, createdAt: now}
}

func (c *Client) getQRJar(qrID string) http.CookieJar {
	c.qrMu.Lock()
	defer c.qrMu.Unlock()
	att, ok := c.qrSessions[qrID]
	if !ok {
		return nil
	}
	if c.now().Sub(att.createdAt) > qrJarTTL {
		delete(c.qrSessions, qrID)
		return nil
	}
	return att.jar
}

func (c *Client) deleteQRJar(qrID string) {
	c.qrMu.Lock()
	delete(c.qrSessions, qrID)
	c.qrMu.Unlock()
}

func (c *Client) QRStart(ctx context.Context) (QRCode, error) {
	jar, _ := cookiejar.New(nil)
	env, _, err := c.doJSON(ctx, requestSpec{
		Host:  HostPassport,
		Path:  "/web/qrCode/gen",
		Query: url.Values{"level": {"L"}},
		Jar:   jar,
	})
	if err != nil {
		return QRCode{}, err
	}
	var payload struct {
		QRID string `json:"qrId"`
		Img  string `json:"img"`
	}
	if err := unmarshalDataOrRoot(env, &payload); err != nil {
		return QRCode{}, err
	}
	qrID := strings.TrimSpace(payload.QRID)
	imgB64 := strings.TrimSpace(payload.Img)
	if idx := strings.Index(imgB64, "base64,"); idx >= 0 {
		imgB64 = strings.TrimSpace(imgB64[idx+len("base64,"):])
	}
	if qrID == "" || imgB64 == "" {
		return QRCode{}, errors.New("xm: empty qrId or qr image from passport")
	}
	pngBytes, err := decodeBase64Flex(imgB64)
	if err != nil {
		return QRCode{}, fmt.Errorf("xm: decode qr png: %w", err)
	}
	cleanB64 := strings.NewReplacer("\r", "", "\n", "", " ", "").Replace(imgB64)
	c.putQRJar(qrID, jar)
	return QRCode{
		ID:        qrID,
		ImagePNG:  pngBytes,
		DataURL:   "data:image/png;base64," + cleanB64,
		ExpiresIn: 120,
	}, nil
}

func (c *Client) QRPoll(ctx context.Context, qrID string) (QRPollResult, error) {
	id := strings.TrimSpace(qrID)
	if id == "" {
		return QRPollResult{}, errors.New("xm: empty qrId")
	}
	jar := c.getQRJar(id)
	if jar == nil {
		jar, _ = cookiejar.New(nil)
	}
	ts := strconv.FormatInt(c.now().UnixMilli(), 10)
	path := fmt.Sprintf("/web/qrCode/check/%s/%s", url.PathEscape(id), ts)
	body, resp, err := c.doRaw(ctx, requestSpec{
		Host: HostPassport,
		Path: path,
		Jar:  jar,
	})
	if err != nil {
		return QRPollResult{}, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return QRPollResult{}, &apiError{Host: HostPassport, Path: path, StatusCode: resp.StatusCode, Msg: resp.Status}
	}

	var env struct {
		Ret      flexInt64  `json:"ret"`
		Msg      string     `json:"msg"`
		UID      flexString `json:"uid"`
		Token    string     `json:"token"`
		Nickname string     `json:"nickname"`
		NickName string     `json:"nickName"`
		Avatar   string     `json:"avatar"`
		IsVIP    flexBool   `json:"isVip"`
		Data     *struct {
			UID      flexString `json:"uid"`
			Token    string     `json:"token"`
			Nickname string     `json:"nickname"`
			NickName string     `json:"nickName"`
			Avatar   string     `json:"avatar"`
			IsVIP    flexBool   `json:"isVip"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &env); err != nil {
		return QRPollResult{}, fmt.Errorf("xm: decode qr check: %w", err)
	}

	switch int(env.Ret) {
	case 32000, 32002:
		return QRPollResult{Status: QRWaiting, Message: env.Msg}, nil
	case 32001:
		c.deleteQRJar(id)
		return QRPollResult{Status: QRExpired, Message: firstNonEmpty(env.Msg, "二维码已过期")}, nil
	case 0:
	default:
		return QRPollResult{}, &apiError{Host: HostPassport, Path: path, StatusCode: resp.StatusCode, Ret: int(env.Ret), Msg: env.Msg}
	}

	rawTok, rawDev := extractAuthFromHTTPResponse(resp, jar)
	if rawTok == "" {
		jsonUID := env.UID.String()
		jsonTok := strings.TrimSpace(env.Token)
		if env.Data != nil {
			jsonUID = firstNonEmpty(jsonUID, env.Data.UID.String())
			jsonTok = firstNonEmpty(jsonTok, env.Data.Token)
		}
		if strings.Contains(jsonTok, "&") || strings.Contains(jsonTok, "%26") {
			rawTok = jsonTok
		} else if jsonUID != "" && jsonTok != "" {
			rawTok = jsonUID + "&" + jsonTok
		}
	}

	uid, tok, ok := NormalizeToken(rawTok)
	if !ok {
		return QRPollResult{}, errors.New("xm: qr check succeeded without a valid 1&_token")
	}

	sess := c.buildCandidateSession(uid, tok, rawDev)
	sess.Nickname = firstNonEmpty(env.Nickname, env.NickName)
	sess.AvatarURL = NormalizeImageURL(env.Avatar)
	sess.IsVIP = bool(env.IsVIP)
	if env.Data != nil {
		sess.Nickname = firstNonEmpty(sess.Nickname, env.Data.Nickname, env.Data.NickName)
		if sess.AvatarURL == "" {
			sess.AvatarURL = NormalizeImageURL(env.Data.Avatar)
		}
		sess.IsVIP = sess.IsVIP || bool(env.Data.IsVIP)
	}

	if enriched, perr := c.fetchProfile(ctx, sess); perr == nil {
		sess = enriched
	}
	if sess.Nickname == "" {
		sess.Nickname = "用户" + sess.UID
	}

	c.mu.Lock()
	c.session = sess
	_ = c.saveSessionLocked()
	c.mu.Unlock()
	c.deleteQRJar(id)

	return QRPollResult{
		Status:  QROK,
		Message: "登录成功",
		Session: sess,
	}, nil
}

func extractAuthFromHTTPResponse(resp *http.Response, jar http.CookieJar) (rawToken, deviceID string) {
	checkPair := func(name, val string) {
		n := strings.TrimSpace(name)
		if strings.Contains(n, "%") {
			if u, err := url.QueryUnescape(n); err == nil {
				n = u
			}
		}
		v := strings.TrimSpace(strings.Trim(val, `"`))
		if strings.Contains(v, "%") {
			if u, err := url.QueryUnescape(v); err == nil {
				v = u
			}
		}
		switch n {
		case "1&_token", "_token":
			if _, tok, ok := NormalizeToken(v); ok && rawToken == "" {
				rawToken = tok
			}
		case "1&_device":
			if dev := parseDeviceCookieValue(v); dev != "" && deviceID == "" {
				deviceID = dev
			}
		}
	}

	if resp != nil {
		for _, ck := range resp.Cookies() {
			checkPair(ck.Name, ck.Value)
		}
		for _, line := range resp.Header.Values("Set-Cookie") {
			first, _, _ := strings.Cut(line, ";")
			k, v, ok := strings.Cut(first, "=")
			if ok {
				checkPair(k, v)
			}
		}
		if jar != nil && resp.Request != nil && resp.Request.URL != nil {
			for _, ck := range jar.Cookies(resp.Request.URL) {
				checkPair(ck.Name, ck.Value)
			}
		}
	}
	if jar != nil {
		for _, uStr := range []string{"https://passport.ximalaya.com", "https://www.ximalaya.com"} {
			if u, err := url.Parse(uStr); err == nil {
				for _, ck := range jar.Cookies(u) {
					checkPair(ck.Name, ck.Value)
				}
			}
		}
	}
	return rawToken, deviceID
}

func parseDeviceCookieValue(raw string) string {
	s := strings.TrimSpace(raw)
	if strings.Contains(s, "%") {
		if u, err := url.QueryUnescape(s); err == nil {
			s = u
		}
	}
	s = strings.TrimPrefix(s, "1&_device=")
	parts := strings.Split(s, "&")
	if len(parts) >= 2 && strings.EqualFold(strings.TrimSpace(parts[0]), "android") {
		return strings.TrimSpace(parts[1])
	}
	return ""
}

func (c *Client) buildCandidateSession(uid, token, importedDeviceID string) Session {
	c.mu.RLock()
	devID := strings.TrimSpace(c.session.DeviceID)
	c.mu.RUnlock()
	if strings.TrimSpace(importedDeviceID) != "" {
		devID = strings.TrimSpace(importedDeviceID)
	}
	if devID == "" {
		devID = newUUIDv4()
	}
	return Session{
		UID:      uid,
		Token:    token,
		DeviceID: devID,
	}
}

func (c *Client) ImportCookie(ctx context.Context, raw string) (Session, error) {
	tok, devID := parseImportedAuth(raw)
	uid, normTok, ok := NormalizeToken(tok)
	if !ok {
		return Session{}, fmt.Errorf("%w: missing valid 1&_token (<uid>&<secret>)", ErrNeedLogin)
	}
	sess := c.buildCandidateSession(uid, normTok, devID)
	if enriched, err := c.fetchProfile(ctx, sess); err == nil {
		sess = enriched
	}
	if sess.Nickname == "" {
		sess.Nickname = "用户" + sess.UID
	}
	c.mu.Lock()
	c.session = sess
	if err := c.saveSessionLocked(); err != nil {
		c.mu.Unlock()
		return Session{}, err
	}
	c.mu.Unlock()
	return sess, nil
}

func parseImportedAuth(raw string) (token, deviceID string) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", ""
	}
	if strings.HasPrefix(s, `"`) && strings.HasSuffix(s, `"`) {
		var unquoted string
		if json.Unmarshal([]byte(s), &unquoted) == nil {
			s = strings.TrimSpace(unquoted)
		}
	}

	if strings.HasPrefix(s, "[") {
		var arr []struct {
			Name  string `json:"name"`
			Value string `json:"value"`
		}
		if json.Unmarshal([]byte(s), &arr) == nil {
			for _, item := range arr {
				name := strings.TrimSpace(item.Name)
				if strings.Contains(name, "%") {
					if u, err := url.QueryUnescape(name); err == nil {
						name = u
					}
				}
				switch name {
				case "1&_token", "_token", "token":
					if _, t, ok := NormalizeToken(item.Value); ok && token == "" {
						token = t
					}
				case "1&_device":
					if d := parseDeviceCookieValue(item.Value); d != "" && deviceID == "" {
						deviceID = d
					}
				case "deviceId", "device_id":
					if d := strings.TrimSpace(item.Value); d != "" && deviceID == "" {
						deviceID = d
					}
				}
			}
			return token, deviceID
		}
	}

	if strings.HasPrefix(s, "{") {
		var m map[string]json.RawMessage
		if json.Unmarshal([]byte(s), &m) == nil {
			readStr := func(keys ...string) string {
				for _, k := range keys {
					if v, exists := m[k]; exists {
						var fs flexString
						if json.Unmarshal(v, &fs) == nil && fs.String() != "" {
							return fs.String()
						}
					}
				}
				return ""
			}
			if d := readStr("deviceId", "device_id"); d != "" {
				deviceID = d
			}
			if rawDev := readStr("1&_device", "1%26_device"); rawDev != "" && deviceID == "" {
				deviceID = parseDeviceCookieValue(rawDev)
			}
			if cand := readStr("1&_token", "1%26_token", "_token", "token"); cand != "" {
				if _, t, ok := NormalizeToken(cand); ok {
					return t, deviceID
				}
				if uid := readStr("uid"); uid != "" && isDigits(uid) && !strings.Contains(cand, "&") {
					if _, t, ok := NormalizeToken(uid + "&" + cand); ok {
						return t, deviceID
					}
				}
			}
			if nestedCookie := readStr("cookie", "cookies"); nestedCookie != "" {
				t, d := parseCookieHeaderString(nestedCookie)
				if deviceID == "" {
					deviceID = d
				}
				return t, deviceID
			}
			if nestedArr, ok := m["cookies"]; ok && len(bytes.TrimSpace(nestedArr)) > 0 {
				t, d := parseImportedAuth(string(nestedArr))
				if deviceID == "" {
					deviceID = d
				}
				return t, deviceID
			}
		}
	}

	return parseCookieHeaderString(s)
}

func parseCookieHeaderString(raw string) (token, deviceID string) {
	s := strings.TrimSpace(raw)
	if strings.HasPrefix(strings.ToLower(s), "cookie:") {
		s = strings.TrimSpace(s[len("cookie:"):])
	}
	if !strings.Contains(s, ";") && !strings.Contains(s, "=") {
		if _, t, ok := NormalizeToken(s); ok {
			return t, ""
		}
	}
	parts := strings.FieldsFunc(s, func(r rune) bool {
		return r == ';' || r == '\n' || r == '\r'
	})
	for _, part := range parts {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		k, v, found := strings.Cut(part, "=")
		if !found {
			if _, t, ok := NormalizeToken(part); ok && token == "" {
				token = t
			}
			continue
		}
		k = strings.TrimSpace(k)
		if strings.Contains(k, "%") {
			if u, err := url.QueryUnescape(k); err == nil {
				k = u
			}
		}
		v = strings.TrimSpace(v)
		switch k {
		case "1&_token", "_token", "token":
			if _, t, ok := NormalizeToken(v); ok && token == "" {
				token = t
			}
		case "1&_device":
			if d := parseDeviceCookieValue(v); d != "" && deviceID == "" {
				deviceID = d
			}
		case "deviceId", "device_id":
			if v != "" && deviceID == "" {
				deviceID = v
			}
		}
	}
	return token, deviceID
}

func (c *Client) fetchProfile(ctx context.Context, sess Session) (Session, error) {
	if env, _, err := c.doJSON(ctx, requestSpec{
		Host:    HostWWW,
		Path:    "/revision/user/basic",
		Session: &sess,
	}); err == nil {
		var basic struct {
			UID      flexString `json:"uid"`
			NickName string     `json:"nickName"`
			Nickname string     `json:"nickname"`
			LogoPic  string     `json:"logoPic"`
			Avatar   string     `json:"avatar"`
			IsVIP    flexBool   `json:"isVip"`
			VIPType  flexInt64  `json:"vipType"`
			IsLogin  *flexBool  `json:"isLogin"`
		}
		if unmarshalDataOrRoot(env, &basic) == nil {
			nick := firstNonEmpty(basic.NickName, basic.Nickname)
			if nick != "" || (basic.IsLogin != nil && bool(*basic.IsLogin)) {
				if nick != "" {
					sess.Nickname = nick
				}
				if av := NormalizeImageURL(firstNonEmpty(basic.LogoPic, basic.Avatar)); av != "" {
					sess.AvatarURL = av
				}
				sess.IsVIP = sess.IsVIP || bool(basic.IsVIP) || basic.VIPType > 0
				return sess, nil
			}
		}
	}

	ts := strconv.FormatInt(c.now().UnixMilli(), 10)
	env, _, err := c.doJSON(ctx, requestSpec{
		Host:    HostMobile,
		Path:    "/fmobile-user/homePage/ts-" + ts,
		Query:   url.Values{"device": {"android"}, "uid": {sess.UID}},
		Session: &sess,
	})
	if err != nil {
		return sess, err
	}
	var mobileUser struct {
		Nickname        string    `json:"nickname"`
		NickName        string    `json:"nickName"`
		MobileLargeLogo string    `json:"mobileLargeLogo"`
		SmallLogo       string    `json:"smallLogo"`
		LogoPic         string    `json:"logoPic"`
		Avatar          string    `json:"avatar"`
		IsVIP           flexBool  `json:"isVip"`
		VIPType         flexInt64 `json:"vipType"`
		UserInfo        *struct {
			Nickname        string    `json:"nickname"`
			NickName        string    `json:"nickName"`
			MobileLargeLogo string    `json:"mobileLargeLogo"`
			SmallLogo       string    `json:"smallLogo"`
			LogoPic         string    `json:"logoPic"`
			IsVIP           flexBool  `json:"isVip"`
			VIPType         flexInt64 `json:"vipType"`
		} `json:"userInfo"`
	}
	if err := unmarshalDataOrRoot(env, &mobileUser); err != nil {
		return sess, err
	}
	nick := firstNonEmpty(mobileUser.Nickname, mobileUser.NickName)
	avatar := firstNonEmpty(mobileUser.MobileLargeLogo, mobileUser.LogoPic, mobileUser.SmallLogo, mobileUser.Avatar)
	isVIP := bool(mobileUser.IsVIP) || mobileUser.VIPType > 0
	if ui := mobileUser.UserInfo; ui != nil {
		nick = firstNonEmpty(nick, ui.Nickname, ui.NickName)
		avatar = firstNonEmpty(avatar, ui.MobileLargeLogo, ui.LogoPic, ui.SmallLogo)
		isVIP = isVIP || bool(ui.IsVIP) || ui.VIPType > 0
	}
	if nick != "" {
		sess.Nickname = nick
	}
	if av := NormalizeImageURL(avatar); av != "" {
		sess.AvatarURL = av
	}
	sess.IsVIP = sess.IsVIP || isVIP
	return sess, nil
}

func (c *Client) Logout(context.Context) error {
	c.mu.Lock()
	devID := c.session.DeviceID
	if devID == "" {
		devID = newUUIDv4()
	}
	c.session = Session{DeviceID: devID}
	clear(c.cloudSubIDs)
	err := c.saveSessionLocked()
	c.mu.Unlock()
	return err
}

func (c *Client) IsSubscribed(albumID string) bool {
	id := strings.TrimSpace(albumID)
	if id == "" {
		return false
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	for _, a := range c.subs {
		if a.ID == id {
			return true
		}
	}
	return c.cloudSubIDs[id]
}

func (c *Client) Subscriptions(ctx context.Context) ([]Album, error) {
	c.mu.RLock()
	local := slices.Clone(c.subs)
	loggedIn := c.session.LoggedIn()
	c.mu.RUnlock()

	if !loggedIn {
		return local, nil
	}

	cloud, err := c.fetchCloudSubscriptions(ctx, 1, 30)
	if err != nil {
		if len(local) > 0 {
			return local, nil
		}
		return nil, err
	}

	c.mu.Lock()
	clear(c.cloudSubIDs)
	for _, a := range cloud {
		if a.ID != "" {
			c.cloudSubIDs[a.ID] = true
		}
	}
	c.mu.Unlock()

	byID := make(map[string]int, len(local)+len(cloud))
	merged := make([]Album, 0, len(local)+len(cloud))
	for _, a := range local {
		if a.ID == "" {
			continue
		}
		byID[a.ID] = len(merged)
		merged = append(merged, a)
	}
	for _, a := range cloud {
		if a.ID == "" {
			continue
		}
		if idx, exists := byID[a.ID]; exists {
			merged[idx] = mergeAlbum(merged[idx], a)
			continue
		}
		byID[a.ID] = len(merged)
		merged = append(merged, a)
	}
	return merged, nil
}

func (c *Client) fetchCloudSubscriptions(ctx context.Context, page, size int) ([]Album, error) {
	if page < 1 {
		page = 1
	}
	if size <= 0 {
		size = 30
	}
	sign := "1"
	if page == 1 {
		sign = "2"
	}
	ts := strconv.FormatInt(c.now().UnixMilli(), 10)
	env, _, err := c.doJSON(ctx, requestSpec{
		Host: HostMobile,
		Path: "/fsubscribe-web/subscribe/comprehensive/rank/" + ts,
		Query: url.Values{
			"pageId": {strconv.Itoa(page)},
			"sign":   {sign},
			"size":   {strconv.Itoa(size)},
		},
	})
	if err != nil {
		return nil, err
	}
	var payload struct {
		AlbumsInfo []rawAlbum `json:"albumsInfo"`
		Subscribes []rawAlbum `json:"subscribes"`
		List       []rawAlbum `json:"list"`
		Albums     []rawAlbum `json:"albums"`
	}
	if err := unmarshalDataOrRoot(env, &payload); err != nil {
		return nil, err
	}
	rawList := firstSlice(payload.AlbumsInfo, payload.Subscribes, payload.List, payload.Albums)
	out := make([]Album, 0, len(rawList))
	for _, ra := range rawList {
		if a := ra.toAlbum(); a.ID != "" {
			out = append(out, a)
		}
	}
	return sanitizeAlbums(out), nil
}

func (c *Client) SetSubscribed(ctx context.Context, album Album, subscribed bool) error {
	album.ID = strings.TrimSpace(album.ID)
	if album.ID == "" {
		return errors.New("xm: empty album id")
	}
	if subscribed && strings.TrimSpace(album.Title) == "" {
		if det, err := c.AlbumDetail(ctx, album.ID); err == nil {
			album = mergeAlbum(album, det)
		}
	}
	album.CoverURL = NormalizeImageURL(album.CoverURL)
	if subscribed && album.Title == "" {
		album.Title = "专辑 " + album.ID
	}

	c.mu.Lock()
	if subscribed {
		updated := false
		for i, cur := range c.subs {
			if cur.ID == album.ID {
				c.subs[i] = mergeAlbum(cur, album)
				updated = true
				break
			}
		}
		if !updated {
			c.subs = append([]Album{album}, c.subs...)
		}
	} else {
		c.subs = slices.DeleteFunc(c.subs, func(a Album) bool { return a.ID == album.ID })
	}
	saveErr := c.saveSubsLocked()
	loggedIn := c.session.LoggedIn()
	c.mu.Unlock()

	if saveErr != nil {
		return saveErr
	}

	if loggedIn {
		subPath := "/subscribe/album/subscribe/delete"
		if subscribed {
			subPath = "/subscribe/album-subscribe/and/ask-anchor-info"
		}
		form := url.Values{"albumId": {album.ID}}.Encode()
		if _, _, err := c.doJSON(ctx, requestSpec{
			Host:        HostMobile,
			Method:      http.MethodPost,
			Path:        subPath,
			Body:        []byte(form),
			ContentType: "application/x-www-form-urlencoded",
			WriteOp:     true,
		}); err != nil {
			return err
		}
		c.mu.Lock()
		if subscribed {
			c.cloudSubIDs[album.ID] = true
		} else {
			delete(c.cloudSubIDs, album.ID)
		}
		c.mu.Unlock()
	}
	return nil
}

const maxLocalHistory = 100

func (c *Client) History(ctx context.Context, page, pageSize int) ([]HistoryEntry, error) {
	if page < 1 {
		page = 1
	}
	if pageSize <= 0 {
		pageSize = 30
	}

	c.mu.RLock()
	local := slices.Clone(c.history)
	loggedIn := c.session.LoggedIn()
	c.mu.RUnlock()

	if !loggedIn {
		return sliceHistoryPage(local, page, pageSize), nil
	}

	cloud, err := c.fetchCloudHistory(ctx, page, pageSize)
	if err != nil {
		return sliceHistoryPage(local, page, pageSize), nil
	}
	if page > 1 {
		return cloud, nil
	}
	return mergeHistoryEntries(local, cloud, pageSize), nil
}

func sliceHistoryPage(all []HistoryEntry, page, pageSize int) []HistoryEntry {
	start := (page - 1) * pageSize
	if start >= len(all) {
		return nil
	}
	end := min(start+pageSize, len(all))
	return slices.Clone(all[start:end])
}

func mergeHistoryEntries(local, cloud []HistoryEntry, limit int) []HistoryEntry {
	byAlbum := make(map[string]int, len(local)+len(cloud))
	out := make([]HistoryEntry, 0, len(local)+len(cloud))
	for _, e := range append(slices.Clone(local), cloud...) {
		if e.AlbumID == "" {
			continue
		}
		if idx, ok := byAlbum[e.AlbumID]; ok {
			cur := out[idx]
			if e.UpdatedAt.After(cur.UpdatedAt) {
				if e.AlbumTitle == "" {
					e.AlbumTitle = cur.AlbumTitle
				}
				if e.CoverURL == "" {
					e.CoverURL = cur.CoverURL
				}
				if e.Author == "" {
					e.Author = cur.Author
				}
				if e.TrackTitle == "" && e.TrackID == cur.TrackID {
					e.TrackTitle = cur.TrackTitle
				}
				if e.OrderNo == 0 && e.TrackID == cur.TrackID {
					e.OrderNo = cur.OrderNo
				}
				out[idx] = e
			}
			continue
		}
		byAlbum[e.AlbumID] = len(out)
		out = append(out, e)
	}
	slices.SortStableFunc(out, func(a, b HistoryEntry) int {
		switch {
		case a.UpdatedAt.After(b.UpdatedAt):
			return -1
		case b.UpdatedAt.After(a.UpdatedAt):
			return 1
		default:
			return 0
		}
	})
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

func (c *Client) fetchCloudHistory(ctx context.Context, page, pageSize int) ([]HistoryEntry, error) {
	entries, err := c.fetchNyxCloudHistory(ctx, page, pageSize)
	if err == nil {
		return entries, nil
	}
	return c.fetchLegacyCloudHistory(ctx, page, pageSize)
}

func (c *Client) fetchNyxCloudHistory(ctx context.Context, page, pageSize int) ([]HistoryEntry, error) {
	const nyxPageSize = 100
	need := page * pageSize
	maxPages := max(3, (need+nyxPageSize-1)/nyxPageSize+2)
	if maxPages > 10 {
		maxPages = 10
	}

	byAlbum := make(map[string]int, need)
	out := make([]HistoryEntry, 0, need)
	for nyxPage := 1; nyxPage <= maxPages; nyxPage++ {
		rows, hasMore, err := c.queryNyxHistoryPage(ctx, nyxPage, nyxPageSize)
		if err != nil {
			if nyxPage == 1 {
				return nil, err
			}
			break
		}
		for _, row := range rows {
			entry, ok := parseNyxHistoryRow(row)
			if !ok {
				continue
			}
			if idx, exists := byAlbum[entry.AlbumID]; exists {
				if entry.UpdatedAt.After(out[idx].UpdatedAt) {
					if entry.AlbumTitle == "" {
						entry.AlbumTitle = out[idx].AlbumTitle
					}
					if entry.CoverURL == "" {
						entry.CoverURL = out[idx].CoverURL
					}
					if entry.TrackTitle == "" && entry.TrackID == out[idx].TrackID {
						entry.TrackTitle = out[idx].TrackTitle
					}
					out[idx] = entry
				}
				continue
			}
			byAlbum[entry.AlbumID] = len(out)
			out = append(out, entry)
		}
		if !hasMore || len(rows) == 0 || len(out) >= need {
			break
		}
	}

	slices.SortStableFunc(out, func(a, b HistoryEntry) int {
		switch {
		case a.UpdatedAt.After(b.UpdatedAt):
			return -1
		case b.UpdatedAt.After(a.UpdatedAt):
			return 1
		default:
			return 0
		}
	})
	return sliceHistoryPage(out, page, pageSize), nil
}

func (c *Client) fetchLegacyCloudHistory(ctx context.Context, page, pageSize int) ([]HistoryEntry, error) {
	ts := strconv.FormatInt(c.now().UnixMilli(), 10)
	env, _, err := c.doJSON(ctx, requestSpec{
		Host: HostMobile,
		Path: "/fmobile-playhistory/playhistory/queryByUid/ts-" + ts,
		Query: url.Values{
			"device":   {"android"},
			"pageId":   {strconv.Itoa(page)},
			"pageSize": {strconv.Itoa(pageSize)},
		},
	})
	if err != nil {
		return nil, err
	}

	type rawHist struct {
		AlbumID     flexString `json:"albumId"`
		AlbumTitle  string     `json:"albumTitle"`
		AlbumName   string     `json:"albumName"`
		CoverLarge  string     `json:"coverLarge"`
		CoverPath   string     `json:"coverPath"`
		CoverSmall  string     `json:"coverSmall"`
		Cover       string     `json:"cover"`
		AnchorName  string     `json:"anchorName"`
		Nickname    string     `json:"nickname"`
		TrackID     flexString `json:"trackId"`
		TrackTitle  string     `json:"trackTitle"`
		Title       string     `json:"title"`
		OrderNo     flexInt64  `json:"orderNo"`
		OrderNum    flexInt64  `json:"orderNum"`
		BreakSecond flexInt64  `json:"breakSecond"`
		Position    flexInt64  `json:"position"`
		Length      flexInt64  `json:"length"`
		Duration    flexInt64  `json:"duration"`
		EndedAt     flexInt64  `json:"endedAt"`
		UpdatedAt   flexInt64  `json:"updatedAt"`
		ListenTime  flexInt64  `json:"listenTime"`
	}
	var list []rawHist
	data := unwrapJSON(env.Data)
	if len(data) > 0 && data[0] == '[' {
		_ = json.Unmarshal(data, &list)
	} else {
		var payload struct {
			List    []rawHist `json:"list"`
			Records []rawHist `json:"records"`
			History []rawHist `json:"history"`
		}
		_ = unmarshalDataOrRoot(env, &payload)
		list = firstSlice(payload.List, payload.Records, payload.History)
	}

	out := make([]HistoryEntry, 0, len(list))
	for _, rh := range list {
		aid := rh.AlbumID.String()
		tid := rh.TrackID.String()
		if aid == "" {
			continue
		}
		tsVal := firstPositive(rh.EndedAt, rh.ListenTime, rh.UpdatedAt)
		var updated time.Time
		if tsVal >= 1e12 {
			updated = time.UnixMilli(tsVal)
		} else if tsVal > 0 {
			updated = time.Unix(tsVal, 0)
		}
		out = append(out, HistoryEntry{
			AlbumID:     aid,
			AlbumTitle:  firstNonEmpty(rh.AlbumTitle, rh.AlbumName),
			CoverURL:    NormalizeImageURL(firstNonEmpty(rh.CoverLarge, rh.CoverPath, rh.Cover, rh.CoverSmall)),
			Author:      firstNonEmpty(rh.AnchorName, rh.Nickname),
			TrackID:     tid,
			TrackTitle:  firstNonEmpty(rh.TrackTitle, rh.Title),
			OrderNo:     int(firstPositive(rh.OrderNo, rh.OrderNum)),
			PositionSec: int(firstPositive(rh.BreakSecond, rh.Position)),
			DurationSec: int(firstPositive(rh.Length, rh.Duration)),
			UpdatedAt:   updated,
		})
	}
	return out, nil
}

func (c *Client) ReportHistory(ctx context.Context, entry HistoryEntry) error {
	entry.AlbumID = strings.TrimSpace(entry.AlbumID)
	entry.TrackID = strings.TrimSpace(entry.TrackID)
	if entry.AlbumID == "" || entry.TrackID == "" {
		return nil
	}
	if entry.UpdatedAt.IsZero() {
		entry.UpdatedAt = c.now()
	}
	entry.CoverURL = NormalizeImageURL(entry.CoverURL)

	c.mu.Lock()
	c.history = slices.DeleteFunc(c.history, func(h HistoryEntry) bool { return h.AlbumID == entry.AlbumID })
	c.history = append([]HistoryEntry{entry}, c.history...)
	if len(c.history) > maxLocalHistory {
		c.history = c.history[:maxLocalHistory]
	}
	_ = c.saveHistoryLocked()
	sess := c.session
	c.mu.Unlock()

	if !sess.LoggedIn() {
		return nil
	}

	// XMPlus xmly_history.sync verbatim: string IDs under type/itemId/childId
	// with direction, all numeric fields as decimal strings. int64 positions
	// can exceed a second of nanosecond math, so clamp at int32 like XMPlus.
	endMs := entry.UpdatedAt.UnixMilli()
	startMs := max(0, endMs-int64(entry.PositionSec)*1000)
	pos := max(0, entry.PositionSec)
	if entry.DurationSec > 0 && pos > entry.DurationSec {
		pos = entry.DurationSec
	}
	rec := map[string]any{
		"type":        "1",
		"itemId":      entry.AlbumID,
		"childId":     entry.TrackID,
		"breakSecond": strconv.Itoa(pos),
		"direction":   0,
		"startedAt":   strconv.FormatInt(startMs, 10),
		"endedAt":     strconv.FormatInt(endMs, 10),
	}
	recordsJSON, err := json.Marshal([]any{rec})
	if err != nil {
		return err
	}
	mergeStr := string(recordsJSON)
	// Verified live: the signature token is the bare secret — XMPlus strips
	// the leading "uid&" before signing (its token.split('&').skip(1)), and
	// the collector answers 500 to anything signed with the full token.
	sig := signHistoryMerge(map[string]string{
		"mergeRecords": mergeStr,
		"uid":          sess.UID,
		"token":        bareTokenSecret(sess.Token),
		"device":       "android",
		"deviceId":     sess.DeviceID,
		"version":      "3.4.10",
		"channel":      "and-f5",
		"impl":         "com.ximalaya.ting.lite",
	})
	form := url.Values{
		"mergeRecords": {mergeStr},
		"signature":    {sig},
	}.Encode()

	env, _, err := c.doJSON(ctx, requestSpec{
		Host:        HostCollector,
		Method:      http.MethodPost,
		Path:        "/nyx/v1/history/merge/android",
		Body:        []byte(form),
		ContentType: "application/x-www-form-urlencoded",
		Session:     &sess,
		WriteOp:     true,
	})
	if err != nil {
		return err
	}
	// XMPlus confirms the write through data.syncPoint: a merge acknowledged
	// without one was not actually recorded (the collector answers a bare
	// ret=0 to requests it silently dropped).
	// The confirmation carries syncPoint as a millisecond timestamp; a
	// missing or non-positive value means the write was not recorded.
	var confirm struct {
		SyncPoint *flexInt64 `json:"syncPoint"`
	}
	data := unwrapJSON(env.Data)
	if len(data) > 0 {
		if err := json.Unmarshal(data, &confirm); err != nil {
			return fmt.Errorf("xm: decode history merge confirmation: %w", err)
		}
	}
	if confirm.SyncPoint == nil || int64(*confirm.SyncPoint) <= 0 {
		return errors.New("xm: history sync was not confirmed by the server")
	}
	return nil
}

func bareTokenSecret(token string) string {
	if _, rest, ok := strings.Cut(token, "&"); ok {
		return rest
	}
	return token
}

func numOrString(s string) any {
	if n, err := strconv.ParseInt(s, 10, 64); err == nil {
		return n
	}
	return s
}

// HistoryEntryFor finds the newest cloud entry for one album in the nyx
// sync store — the same store ReportHistory merges into, which the phone
// app also writes. It is NOT the /fmobile-playhistory feed: that endpoint
// rate-limits so hard that a few quick album opens earn minutes of 403s,
// while nyx is built for sync traffic. Rows are newest-first and keyed per
// album, so a hit is always the freshest state of that album.
// Callers pass a bounded context: at play start a slow network must fall
// back to the local resume position instead of delaying playback.
func (c *Client) HistoryEntryFor(ctx context.Context, albumID string) (HistoryEntry, bool, error) {
	albumID = strings.TrimSpace(albumID)
	if albumID == "" || !c.CurrentSession().LoggedIn() {
		return HistoryEntry{}, false, nil
	}
	// Flipping between episodes of one album would otherwise re-query every
	// time; the freshest value it can answer is what the player itself will
	// merge seconds later anyway.
	c.mu.Lock()
	hit := c.cloudHistLookup
	fresh := hit.albumID == albumID && time.Since(hit.at) < 30*time.Second
	c.mu.Unlock()
	if fresh {
		return hit.entry, hit.found, nil
	}
	entry, found, err := c.scanNyxHistoryFor(ctx, albumID)
	c.mu.Lock()
	c.cloudHistLookup = cloudHistLookup{albumID: albumID, entry: entry, found: found, at: time.Now()}
	c.mu.Unlock()
	return entry, found, err
}

type nyxHistoryRow struct {
	Type       flexInt64  `json:"type"`
	DeleteTime flexInt64  `json:"deleteTime"`
	ItemID     flexString `json:"itemId"`
	ItemTitle  string     `json:"itemTitle"`
	ItemCover  string     `json:"itemCoverUrl"`
	ChildID    flexString `json:"childId"`
	ChildTitle string     `json:"childTitle"`
	BreakSec   flexInt64  `json:"breakSecond"`
	Length     flexInt64  `json:"length"`
	EndedAt    flexInt64  `json:"endedAt"`
}

func (c *Client) queryNyxHistoryPage(ctx context.Context, page, pageSize int) ([]nyxHistoryRow, bool, error) {
	sess := c.CurrentSession()
	env, _, err := c.doJSON(ctx, requestSpec{
		Host:   HostMobwsa,
		Method: http.MethodGet,
		Path:   "/nyx/v1/history/query/android",
		Query: url.Values{
			"pageId":    {strconv.Itoa(page)},
			"pageSize":  {strconv.Itoa(pageSize)},
			"syncPoint": {"0"},
			"timeStamp": {strconv.FormatInt(c.now().UnixMilli(), 10)},
			"uid":       {sess.UID},
		},
	})
	if err != nil {
		return nil, false, err
	}
	var data struct {
		HasMore      bool            `json:"hasMore"`
		ListenModels []nyxHistoryRow `json:"listenModels"`
	}
	if err := unmarshalDataOrRoot(env, &data); err != nil {
		return nil, false, err
	}
	return data.ListenModels, data.HasMore, nil
}

func parseNyxHistoryRow(row nyxHistoryRow) (HistoryEntry, bool) {
	// XMPlus normalize(): listen records are type 1 (tracks) or 9,
	// and a positive deleteTime means the row is tombstoned.
	if int(row.Type) != 1 && int(row.Type) != 9 {
		return HistoryEntry{}, false
	}
	if int64(row.DeleteTime) > 0 {
		return HistoryEntry{}, false
	}
	aid := strings.TrimSpace(row.ItemID.String())
	if aid == "" {
		return HistoryEntry{}, false
	}
	pos := int(row.BreakSec)
	if pos < 0 {
		pos = 0
	}
	dur := int(row.Length)
	if dur < 0 {
		dur = 0
	}
	if dur > 0 && pos > dur {
		pos = dur
	}
	var updated time.Time
	if ms := int64(row.EndedAt); ms >= 1e12 {
		updated = time.UnixMilli(ms)
	} else if ms > 0 {
		updated = time.Unix(ms, 0)
	}
	return HistoryEntry{
		AlbumID:     aid,
		AlbumTitle:  strings.TrimSpace(row.ItemTitle),
		CoverURL:    NormalizeImageURL(row.ItemCover),
		TrackID:     strings.TrimSpace(row.ChildID.String()),
		TrackTitle:  strings.TrimSpace(row.ChildTitle),
		PositionSec: pos,
		DurationSec: dur,
		UpdatedAt:   updated,
	}, true
}

func (c *Client) scanNyxHistoryFor(ctx context.Context, albumID string) (HistoryEntry, bool, error) {
	for page := 1; page <= 3; page++ {
		rows, hasMore, err := c.queryNyxHistoryPage(ctx, page, 100)
		if err != nil {
			return HistoryEntry{}, false, err
		}
		for _, row := range rows {
			entry, ok := parseNyxHistoryRow(row)
			if !ok || entry.AlbumID != albumID {
				continue
			}
			return entry, true, nil
		}
		if !hasMore || len(rows) == 0 {
			break
		}
	}
	return HistoryEntry{}, false, nil
}
