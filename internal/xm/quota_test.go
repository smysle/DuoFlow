package xm

import (
	"encoding/base64"
	"encoding/json"
	"strconv"
	"testing"
	"time"
)

func TestSignActivityParamsVector(t *testing.T) {
	// Cross-checked against XMPlus XmlyCrypto.activitySignature: sorted keys
	// joined as "k=v&", material appended, the whole string lowercased, MD5
	// hex. The lowercase fold also hits "deviceId" and the device value here.
	got := signActivityParams(map[string]string{
		"deviceId":  "dev-ABC-123",
		"timestamp": "1700000000123",
		"uid":       "778899",
	})
	const want = "4c5a87fda95e8d266331b2e6f5669a72"
	if got != want {
		t.Fatalf("signActivityParams = %q, want %q", got, want)
	}
}

func TestSignRewardClaimVector(t *testing.T) {
	got := signRewardClaim("f47ac10b-58cc-4372-a567-0e02b2c3d479", "778899", 1700000000456)
	const want = "68eace1e2f0e3f75825e0dc9b0e899d4"
	if got != want {
		t.Fatalf("signRewardClaim = %q, want %q", got, want)
	}
}

func TestDecryptQuotaCipherFreshnessWindow(t *testing.T) {
	now := time.UnixMilli(1700000000000)
	encrypt := func(plain string) string {
		ct, err := aesECBEncrypt(liteDurationKey, []byte(plain))
		if err != nil {
			t.Fatal(err)
		}
		return base64.StdEncoding.EncodeToString(ct)
	}
	stamp := func(delta time.Duration) string {
		return strconv.FormatInt(now.Add(delta).UnixMilli(), 10)
	}

	value, ok := decryptQuotaCipher(encrypt("7200|"+stamp(0)), now)
	if !ok || value != "7200" {
		t.Fatalf("fresh cipher = %q, %v", value, ok)
	}

	// A value containing '|' must split at the LAST separator.
	value, ok = decryptQuotaCipher(encrypt("tr|ue|"+stamp(0)), now)
	if !ok || value != "tr|ue" {
		t.Fatalf("pipe value = %q, %v", value, ok)
	}

	// 179 seconds stale is still inside the 180 second window.
	if _, ok := decryptQuotaCipher(encrypt("300|"+stamp(-179*time.Second)), now); !ok {
		t.Fatal("179 second old stamp rejected, want accepted")
	}
	// 179 seconds in the future counts the same (absolute difference).
	if _, ok := decryptQuotaCipher(encrypt("300|"+stamp(179*time.Second)), now); !ok {
		t.Fatal("179 second future stamp rejected, want accepted")
	}
	// 181 seconds is outside the window.
	if _, ok := decryptQuotaCipher(encrypt("300|"+stamp(-181*time.Second)), now); ok {
		t.Fatal("181 second old stamp accepted, want rejected")
	}

	if _, ok := decryptQuotaCipher(encrypt("300"), now); ok {
		t.Fatal("plaintext without timestamp accepted, want rejected")
	}
	if _, ok := decryptQuotaCipher("not-valid-base64!!!", now); ok {
		t.Fatal("garbage input accepted, want rejected")
	}
}

func TestEncryptBaseInfoRequestRewardParams(t *testing.T) {
	now := time.UnixMilli(1700000000123)
	decode := func(enc string) map[string]any {
		t.Helper()
		ct, err := decodeBase64Flex(enc)
		if err != nil {
			t.Fatal(err)
		}
		plain, err := aesECBDecrypt(litePlayKey, ct)
		if err != nil {
			t.Fatal(err)
		}
		var out map[string]any
		if err := json.Unmarshal(plain, &out); err != nil {
			t.Fatal(err)
		}
		return out
	}

	enc, err := encryptBaseInfoRequest("42", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	plain := decode(enc)
	if _, has := plain["a1"]; has {
		t.Errorf("nil reward must omit a1/a2/a3, got %v", plain)
	}

	enc, err = encryptBaseInfoRequest("42", &Quota{RemainingSeconds: 5400}, now)
	if err != nil {
		t.Fatal(err)
	}
	plain = decode(enc)
	if plain["a1"] != "5400" || plain["a2"] != "1700000000123" || plain["a3"] != "0" {
		t.Errorf("reward params = %v, want a1=5400 a2=1700000000123 a3=0", plain)
	}

	enc, err = encryptBaseInfoRequest("42", &Quota{RemainingSeconds: 300, NewDevice: true}, now)
	if err != nil {
		t.Fatal(err)
	}
	if plain = decode(enc); plain["a1"] != "1" {
		t.Errorf("new device a1 = %v, want \"1\" unlimited flag", plain["a1"])
	}
}
