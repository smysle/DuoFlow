package xm

import (
	"bytes"
	"crypto/aes"
	"crypto/md5"
	"crypto/rand"
	"crypto/rc4"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"
)

var (
	tacMaterial     = mustHex("b0b1a8ac34e66efa95c7f4157cf8b6ba33dfc2075e41fb964f2e12dcaa")
	litePlayKey     = mustHex("bf56792c145e706d1dd26c04feba6a8c")
	liteDurationKey = []byte("jkq1hsksjxg4mf2y")
	mpayFileKey     = []byte("a0QnjTaA9YicRj7H")
	mpayEPKey       = []byte("MZe3GV3txvMOKb1p")
)

const (
	tacAppPrefix     = "com.ximalaya.ting.lite!1.3.24!3.4.10.3!"
	historyMergeSalt = "23627d1451047b8d257a96af5db359538f081d651df75b4aa169508547208159"
	activityMaterial = "q35435432sadks2i3546p2ndkcaqiwurhqfebt4kn"
	rewardSalt       = "0ab3443b71834b33be675af744d76ef0aaa74cd2b60c4b67"

	quotaFreshnessWindow = 180 * time.Second
)

func mustHex(s string) []byte {
	b, err := hex.DecodeString(s)
	if err != nil {
		panic("xm: bad hex constant: " + err.Error())
	}
	return b
}

func newUUIDv4() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		binary.BigEndian.Uint32(b[0:4]),
		binary.BigEndian.Uint16(b[4:6]),
		binary.BigEndian.Uint16(b[6:8]),
		binary.BigEndian.Uint16(b[8:10]),
		b[10:16],
	)
}

func aesECBEncrypt(key, plaintext []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	bs := block.BlockSize()
	pad := bs - (len(plaintext) % bs)
	padded := make([]byte, len(plaintext)+pad)
	copy(padded, plaintext)
	for i := len(plaintext); i < len(padded); i++ {
		padded[i] = byte(pad)
	}
	dst := make([]byte, len(padded))
	for off := 0; off < len(padded); off += bs {
		block.Encrypt(dst[off:off+bs], padded[off:off+bs])
	}
	return dst, nil
}

func aesECBDecrypt(key, ciphertext []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	bs := block.BlockSize()
	if len(ciphertext) == 0 || len(ciphertext)%bs != 0 {
		return nil, errors.New("xm: invalid AES-ECB ciphertext length")
	}
	dst := make([]byte, len(ciphertext))
	for off := 0; off < len(ciphertext); off += bs {
		block.Decrypt(dst[off:off+bs], ciphertext[off:off+bs])
	}
	pad := int(dst[len(dst)-1])
	if pad < 1 || pad > bs || pad > len(dst) {
		return nil, errors.New("xm: invalid PKCS#7 padding")
	}
	for _, b := range dst[len(dst)-pad:] {
		if int(b) != pad {
			return nil, errors.New("xm: corrupt PKCS#7 padding")
		}
	}
	return dst[:len(dst)-pad], nil
}

func decodeBase64Flex(s string) ([]byte, error) {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case '\r', '\n', ' ', '\t':
			continue
		case '-':
			b.WriteByte('+')
		case '_':
			b.WriteByte('/')
		case '=':
			continue
		default:
			b.WriteByte(c)
		}
	}
	return base64.RawStdEncoding.DecodeString(b.String())
}

func wrapBase64Lines(s string, width int) string {
	if width <= 0 || len(s) <= width {
		return s
	}
	var out strings.Builder
	out.Grow(len(s) + len(s)/width + 1)
	for i := 0; i < len(s); i += width {
		if i > 0 {
			out.WriteByte('\n')
		}
		end := min(i+width, len(s))
		out.WriteString(s[i:end])
	}
	return out.String()
}

func tacPlayURLAttrs(uid string) string {
	return "b=lite&s=lite_track_play_url&&u=" + uid
}

func tacPlayPageAttrs(uid string) string {
	return "b=lite&s=play&u=" + uid
}

func tacRewardAttrs(uid string) string {
	return "b=lite&s=lite_time_reward&u=" + uid
}

func buildTACTicket(uid, deviceID, attrs string, now time.Time) string {
	var uuid [16]byte
	_, _ = rand.Read(uuid[:])
	uuid[6] = (uuid[6] & 0x0f) | 0x40
	uuid[8] = (uuid[8] & 0x3f) | 0x80
	return buildTACTicketWithUUID(uid, deviceID, attrs, now, uuid)
}

func buildTACTicketWithUUID(uid, deviceID, attrs string, now time.Time, uuid [16]byte) string {
	identity := md5.Sum([]byte(uid + "|" + deviceID))
	var payload [36]byte
	binary.BigEndian.PutUint32(payload[0:4], uint32(now.Unix()))
	copy(payload[4:20], identity[:])
	for i := 0; i < 16; i++ {
		payload[20+i] = uuid[i] ^ identity[i]
	}
	suffix := []byte(tacAppPrefix + attrs)

	h := sha256.New()
	h.Write(payload[:])
	h.Write([]byte("TAC"))
	h.Write(tacMaterial)
	h.Write(suffix)
	digest := h.Sum(nil)

	raw := make([]byte, 0, len(payload)+len(digest)+len(suffix))
	raw = append(raw, payload[:]...)
	raw = append(raw, digest...)
	raw = append(raw, suffix...)
	return "TAC" + base64.RawURLEncoding.EncodeToString(raw)
}

func encryptBaseInfoRequest(trackID string, reward *Quota, now time.Time) (string, error) {
	var req struct {
		Device  string `json:"device"`
		TrackID string `json:"trackId"`
		A1      string `json:"a1,omitempty"`
		A2      string `json:"a2,omitempty"`
		A3      string `json:"a3,omitempty"`
	}
	req.Device = "android"
	req.TrackID = strings.TrimSpace(trackID)
	if reward != nil {
		// XMPlus a1: a newly provisioned device reports the unlimited flag
		// "1", anything else reports its remaining listen seconds.
		req.A1 = strconv.Itoa(reward.RemainingSeconds)
		if reward.NewDevice {
			req.A1 = "1"
		}
		req.A2 = strconv.FormatInt(now.UnixMilli(), 10)
		req.A3 = "0"
	}
	reqPayload, err := json.Marshal(&req)
	if err != nil {
		return "", err
	}
	ct, err := aesECBEncrypt(litePlayKey, reqPayload)
	if err != nil {
		return "", err
	}
	return wrapBase64Lines(base64.URLEncoding.EncodeToString(ct), 76), nil
}

// decryptQuotaCipher decodes the AES-ECB fields of the lite listen-time
// endpoints. The plaintext is "<value>|<millis timestamp>" and is only valid
// within quotaFreshnessWindow of now.
func decryptQuotaCipher(encoded string, now time.Time) (string, bool) {
	ct, err := decodeBase64Flex(encoded)
	if err != nil {
		return "", false
	}
	plain, err := aesECBDecrypt(liteDurationKey, ct)
	if err != nil {
		return "", false
	}
	text := strings.TrimSpace(string(plain))
	div := strings.LastIndexByte(text, '|')
	if div < 0 {
		return "", false
	}
	stamp, err := strconv.ParseInt(strings.TrimSpace(text[div+1:]), 10, 64)
	if err != nil {
		return "", false
	}
	diff := now.UnixMilli() - stamp
	if diff < 0 {
		diff = -diff
	}
	if diff >= quotaFreshnessWindow.Milliseconds() {
		return "", false
	}
	return text[:div], true
}

func signRewardClaim(requestID, uid string, tsMillis int64) string {
	input := requestID + "&" + uid + "&" + strconv.FormatInt(tsMillis, 10) + "&" + rewardSalt
	sum := md5.Sum([]byte(input))
	return hex.EncodeToString(sum[:])
}

func decryptBaseInfoPayload(encoded string) ([]byte, error) {
	ct, err := decodeBase64Flex(encoded)
	if err != nil {
		return nil, fmt.Errorf("xm: decode baseInfo data: %w", err)
	}
	plain, err := aesECBDecrypt(litePlayKey, ct)
	if err != nil {
		return nil, fmt.Errorf("xm: decrypt baseInfo data: %w", err)
	}
	return bytes.TrimSpace(plain), nil
}

func decryptPlayURL(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" || strings.HasPrefix(s, "http://") || strings.HasPrefix(s, "https://") {
		return s, nil
	}
	ct, err := decodeBase64Flex(s)
	if err != nil {
		return "", err
	}
	plain, err := aesECBDecrypt(litePlayKey, ct)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(plain)), nil
}

func decryptMpayFileID(fileID string) (string, error) {
	ct, err := decodeBase64Flex(fileID)
	if err != nil {
		return "", fmt.Errorf("xm: decode fileId: %w", err)
	}
	plain, err := aesECBDecrypt(mpayFileKey, ct)
	if err != nil {
		return "", fmt.Errorf("xm: decrypt fileId: %w", err)
	}
	name := strings.TrimSpace(string(plain))
	if name == "" {
		return "", errors.New("xm: empty decrypted fileId")
	}
	return name, nil
}

func decryptMpayEP(ep string) (buyKey, sign, token, timestamp string, err error) {
	ct, err := decodeBase64Flex(ep)
	if err != nil {
		return "", "", "", "", fmt.Errorf("xm: decode ep: %w", err)
	}
	cipher, err := rc4.NewCipher(mpayEPKey)
	if err != nil {
		return "", "", "", "", err
	}
	dst := make([]byte, len(ct))
	cipher.XORKeyStream(dst, ct)
	parts := strings.Split(strings.TrimSpace(string(dst)), "-")
	if len(parts) != 4 || parts[0] == "" || parts[1] == "" || parts[2] == "" || parts[3] == "" {
		return "", "", "", "", errors.New("xm: invalid decrypted ep parameter")
	}
	return parts[0], parts[1], parts[2], parts[3], nil
}

func buildMpayDownloadURL(domain, apiVersion, fileID, ep, listenerUID string, durationSec int) (string, error) {
	if strings.TrimSpace(listenerUID) == "" {
		return "", ErrNeedLogin
	}
	filename, err := decryptMpayFileID(fileID)
	if err != nil {
		return "", err
	}
	buyKey, sign, token, timestamp, err := decryptMpayEP(ep)
	if err != nil {
		return "", err
	}
	domain = strings.TrimRight(strings.TrimSpace(domain), "/")
	if domain == "" {
		domain = "https://audiopay.cos.tx.xmcdn.com"
	}
	ver := strings.Trim(strings.TrimSpace(apiVersion), "/")
	if ver == "" {
		ver = "1.0.0"
	}
	filename = strings.TrimLeft(filename, "/")
	u := fmt.Sprintf("%s/download/%s/%s?buy_key=%s&duration=%d&sign=%s&timestamp=%s&token=%s&uid=%s&is_charge=true",
		domain, ver, filename, buyKey, durationSec, sign, timestamp, token, strings.TrimSpace(listenerUID))
	return upgradeCDNHTTPS(u), nil
}

// signSortedParams is Ximalaya's canonical form signature: sorted keys joined
// as "k=v&", the endpoint salt appended, the whole string lowercased, then
// MD5 hex. The history merge and lite activity endpoints share this scheme
// with different salts.
func signSortedParams(params map[string]string, salt string) string {
	keys := make([]string, 0, len(params))
	for k := range params {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var buf bytes.Buffer
	for _, k := range keys {
		buf.WriteString(k)
		buf.WriteByte('=')
		buf.WriteString(params[k])
		buf.WriteByte('&')
	}
	buf.WriteString(salt)

	b := buf.Bytes()
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + ('a' - 'A')
		}
	}
	sum := md5.Sum(b)
	return hex.EncodeToString(sum[:])
}

func signHistoryMerge(params map[string]string) string {
	return signSortedParams(params, historyMergeSalt)
}

func signActivityParams(params map[string]string) string {
	return signSortedParams(params, activityMaterial)
}
