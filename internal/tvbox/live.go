package tvbox

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

const maxLiveBytes = 16 << 20

func allowLiveChannelURL(raw string, allowLocal bool) bool {
	s := strings.TrimSpace(raw)
	if s == "" || isUNCPath(s) {
		return false
	}
	if allowLocal {
		return true
	}
	u, err := url.Parse(s)
	if err != nil || len(u.Scheme) <= 1 || strings.EqualFold(u.Scheme, "file") {
		return false
	}
	return true
}

// LoadLive returns the grouped channels of a live source: its inline
// channels, or the M3U / TVBox TXT playlist at src.URL (http(s) or local).
func (c *Client) LoadLive(ctx context.Context, src LiveSource) ([]LiveGroup, error) {
	channels := src.Channels
	if len(channels) == 0 {
		u := strings.TrimSpace(src.URL)
		if u == "" {
			return nil, fmt.Errorf("tvbox: live source %q has no url", src.Name)
		}
		allowLocal := !src.Remote && !isHTTP(u)
		data, _, err := c.fetchSource(ctx, u, src.Headers, maxLiveBytes, allowLocal)
		if err != nil {
			return nil, err
		}
		channels = parsePlaylist(decodeConfigText(string(data)), src.Headers, allowLocal)
	} else {
		filtered := make([]LiveChannel, 0, len(channels))
		for _, ch := range channels {
			ch.Headers = mergeHeaders(src.Headers, ch.Headers)
			if src.Remote {
				var urls []string
				for _, u := range ch.URLs {
					if allowLiveChannelURL(u, false) {
						urls = append(urls, u)
					}
				}
				if len(urls) == 0 {
					continue
				}
				ch.URLs = urls
			}
			filtered = append(filtered, ch)
		}
		channels = filtered
	}
	groups := groupChannels(channels)
	if len(groups) == 0 {
		return nil, fmt.Errorf("tvbox: live source %q has no channels", src.Name)
	}
	return groups, nil
}

var m3uAttrRe = regexp.MustCompile(`([\w-]+)="([^"]*)"`)

// parsePlaylist parses #EXTM3U or TVBox TXT ("分组,#genre#" / "名称,地址1#地址2")
// playlists; defaults are copied into each channel's headers.
func parsePlaylist(text string, defaults map[string]string, allowLocal bool) []LiveChannel {
	text = strings.ReplaceAll(strings.TrimPrefix(text, "\ufeff"), "\r\n", "\n")
	if isM3U(text) {
		return parseM3U(text, defaults, allowLocal)
	}
	return parseLiveTXT(text, defaults, allowLocal)
}

// isM3U reports an M3U playlist by its header anywhere on the first line
// (published lists ship stray bytes such as "&#EXTM3U") or by an #EXTINF
// line, which a TVBox TXT playlist never has.
func isM3U(text string) bool {
	text = strings.TrimSpace(text)
	first, _, _ := strings.Cut(text, "\n")
	return strings.Contains(first, "#EXTM3U") || strings.HasPrefix(text, "#EXTINF") || strings.Contains(text, "\n#EXTINF")
}

func canonicalLiveHeaderKey(k string) string {
	switch strings.ToLower(strings.TrimSpace(k)) {
	case "user-agent", "ua", "http-user-agent":
		return "User-Agent"
	case "referer", "referrer", "http-referer", "http-referrer":
		return "Referer"
	case "origin", "http-origin":
		return "Origin"
	case "cookie", "http-cookie":
		return "Cookie"
	}
	return ""
}

func unescapeHeaderValue(v string) string {
	v = strings.TrimSpace(v)
	if v == "" || !strings.Contains(v, "%") {
		return v
	}
	if dec, err := url.PathUnescape(v); err == nil {
		return strings.TrimSpace(dec)
	}
	return v
}

// parseHeaderQuery parses "User-Agent=...&Referer=..." into canonical live headers.
func parseHeaderQuery(raw string) map[string]string {
	var out map[string]string
	for _, part := range strings.Split(raw, "&") {
		k, v, ok := strings.Cut(part, "=")
		if !ok {
			continue
		}
		key := canonicalLiveHeaderKey(k)
		val := unescapeHeaderValue(v)
		if key == "" || val == "" {
			continue
		}
		if out == nil {
			out = map[string]string{}
		}
		out[key] = val
	}
	return out
}

// splitPipeHeaders strips Kodi/ExoPlayer/TVBox "url|User-Agent=...&Referer=..."
// suffixes and extracts supported request headers.
func splitPipeHeaders(raw string) (string, map[string]string) {
	raw = strings.TrimSpace(raw)
	before, after, ok := strings.Cut(raw, "|")
	if !ok || !strings.Contains(after, "=") {
		return raw, nil
	}
	return strings.TrimSpace(before), parseHeaderQuery(after)
}

func parseM3UAttrs(line string) (map[string]string, int) {
	locs := m3uAttrRe.FindAllStringSubmatchIndex(line, -1)
	if len(locs) == 0 {
		return nil, -1
	}
	attrs := make(map[string]string, len(locs))
	lastEnd := -1
	for _, loc := range locs {
		k := strings.ToLower(line[loc[2]:loc[3]])
		v := strings.TrimSpace(line[loc[4]:loc[5]])
		attrs[k] = v
		lastEnd = loc[1]
	}
	return attrs, lastEnd
}

func m3uAttrHeaders(attrs map[string]string) map[string]string {
	if len(attrs) == 0 {
		return nil
	}
	var out map[string]string
	for k, v := range attrs {
		key := canonicalLiveHeaderKey(k)
		if key == "" || v == "" {
			continue
		}
		if out == nil {
			out = map[string]string{}
		}
		out[key] = v
	}
	return out
}

func parseExtHTTP(raw string) map[string]string {
	parsed := parseHeaderValue(json.RawMessage(strings.TrimSpace(raw)))
	if len(parsed) == 0 {
		return nil
	}
	out := make(map[string]string, len(parsed))
	for k, v := range parsed {
		v = strings.TrimSpace(v)
		if v == "" {
			continue
		}
		if canon := canonicalLiveHeaderKey(k); canon != "" {
			k = canon
		}
		out[k] = v
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func parseKodiProp(raw string) map[string]string {
	k, v, ok := strings.Cut(raw, "=")
	if !ok {
		return nil
	}
	switch strings.ToLower(strings.TrimSpace(k)) {
	case "inputstream.adaptive.stream_headers", "inputstream.adaptive.manifest_headers", "http-headers":
		return parseHeaderQuery(v)
	}
	return nil
}

func parseM3U(text string, defaults map[string]string, allowLocal bool) []LiveChannel {
	var out []LiveChannel
	var cur *LiveChannel
	playlistDefaults := mergeHeaders(defaults, nil)
	var pendingHeaders map[string]string
	applyHeaders := func(h map[string]string) {
		if len(h) == 0 {
			return
		}
		if cur != nil {
			cur.Headers = mergeHeaders(cur.Headers, h)
		} else {
			pendingHeaders = mergeHeaders(pendingHeaders, h)
		}
	}
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		upper := strings.ToUpper(line)
		switch {
		case line == "":
		case strings.HasPrefix(upper, "#EXTM3U") || (len(out) == 0 && cur == nil && strings.Contains(upper, "#EXTM3U")):
			attrs, _ := parseM3UAttrs(line)
			if h := m3uAttrHeaders(attrs); len(h) > 0 {
				playlistDefaults = mergeHeaders(playlistDefaults, h)
			}
		case strings.HasPrefix(upper, "#EXTINF"):
			ch := LiveChannel{Headers: mergeHeaders(playlistDefaults, pendingHeaders)}
			pendingHeaders = nil
			attrs, lastEnd := parseM3UAttrs(line)
			if h := m3uAttrHeaders(attrs); len(h) > 0 {
				ch.Headers = mergeHeaders(ch.Headers, h)
			}
			// The display name follows the first comma after the attributes.
			rest := line
			if lastEnd >= 0 {
				rest = line[lastEnd:]
			} else if i := strings.LastIndex(rest, `"`); i >= 0 {
				rest = rest[i+1:]
			}
			if i := strings.Index(rest, ","); i >= 0 {
				ch.Name = strings.TrimSpace(rest[i+1:])
			}
			ch.Name = firstNonEmpty(ch.Name, attrs["tvg-name"])
			ch.Group = attrs["group-title"]
			ch.Logo = attrs["tvg-logo"]
			cur = &ch
		case strings.HasPrefix(upper, "#EXTGRP:"):
			if cur != nil && cur.Group == "" {
				cur.Group = strings.TrimSpace(line[len("#EXTGRP:"):])
			}
		case strings.HasPrefix(upper, "#EXTVLCOPT:"):
			opt := line[len("#EXTVLCOPT:"):]
			k, v, ok := strings.Cut(opt, "=")
			if !ok {
				continue
			}
			if key := canonicalLiveHeaderKey(k); key != "" {
				if val := strings.TrimSpace(v); val != "" {
					applyHeaders(map[string]string{key: val})
				}
			}
		case strings.HasPrefix(upper, "#EXTHTTP:"):
			applyHeaders(parseExtHTTP(line[len("#EXTHTTP:"):]))
		case strings.HasPrefix(upper, "#KODIPROP:"):
			applyHeaders(parseKodiProp(line[len("#KODIPROP:"):]))
		case strings.HasPrefix(line, "#"):
		default:
			if cur == nil {
				pendingHeaders = nil
				continue
			}
			cleanURL, pipeHdrs := splitPipeHeaders(line)
			if allowLiveChannelURL(cleanURL, allowLocal) {
				if len(pipeHdrs) > 0 {
					cur.Headers = mergeHeaders(cur.Headers, pipeHdrs)
				}
				cur.URLs = []string{safeMediaURL(cleanURL)}
				if cur.Name == "" {
					cur.Name = cleanURL
				}
				out = append(out, *cur)
			}
			cur = nil
			pendingHeaders = nil
		}
	}
	return out
}

func parseLiveTXT(text string, defaults map[string]string, allowLocal bool) []LiveChannel {
	var out []LiveChannel
	group := ""
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "//") {
			continue
		}
		name, rest, ok := strings.Cut(line, ",")
		if !ok {
			continue
		}
		name, rest = strings.TrimSpace(name), strings.TrimSpace(rest)
		if rest == "#genre#" {
			group = name
			continue
		}
		var urls []string
		chHeaders := mergeHeaders(defaults, nil)
		for _, u := range strings.Split(rest, "#") {
			if i := strings.Index(u, "$"); i >= 0 {
				u = u[:i] // "url$线路名"
			}
			u, pipeHdrs := splitPipeHeaders(u)
			if u = strings.TrimSpace(u); u != "" && allowLiveChannelURL(u, allowLocal) {
				urls = append(urls, safeMediaURL(u))
				if len(pipeHdrs) > 0 {
					chHeaders = mergeHeaders(chHeaders, pipeHdrs)
				}
			}
		}
		if name == "" || len(urls) == 0 {
			continue
		}
		out = append(out, LiveChannel{Name: name, Group: group, URLs: urls, Headers: chHeaders})
	}
	return out
}

// groupChannels groups channels in first-seen order and merges channels with
// the same name in a group into one entry with deduplicated URLs.
func groupChannels(channels []LiveChannel) []LiveGroup {
	var groups []LiveGroup
	groupIdx := map[string]int{}
	chanIdx := map[string]int{}
	for _, ch := range channels {
		g := firstNonEmpty(ch.Group, "未分组")
		gi, ok := groupIdx[g]
		if !ok {
			gi = len(groups)
			groupIdx[g] = gi
			groups = append(groups, LiveGroup{Name: g})
		}
		key := g + "\x00" + ch.Name
		ci, ok := chanIdx[key]
		if !ok {
			ch.Group = g
			ch.URLs = appendUnique(nil, ch.URLs...)
			chanIdx[key] = len(groups[gi].Channels)
			groups[gi].Channels = append(groups[gi].Channels, ch)
			continue
		}
		existing := &groups[gi].Channels[ci]
		existing.URLs = appendUnique(existing.URLs, ch.URLs...)
		if existing.Logo == "" {
			existing.Logo = ch.Logo
		}
		if len(existing.Headers) == 0 {
			existing.Headers = ch.Headers
		}
	}
	return groups
}

func appendUnique(dst []string, vals ...string) []string {
	for _, v := range vals {
		if v != "" && !containsString(dst, v) {
			dst = append(dst, v)
		}
	}
	return dst
}
