package aisub

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"douyin/internal/media"
	"douyin/internal/yt"
)

func TestTranscriptionRequestsWAVAndReturnsMediaTimes(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/v1/audio/transcriptions" || r.Header.Get("Authorization") != "Bearer test-key" {
			t.Errorf("unexpected ASR request: %s %s", r.Method, r.URL.Path)
		}
		if err := r.ParseMultipartForm(2 << 20); err != nil {
			t.Error(err)
			w.WriteHeader(400)
			return
		}
		defer r.MultipartForm.RemoveAll()
		if r.FormValue("model") != "whisper" || r.FormValue("language") != "ja" || r.FormValue("response_format") != "verbose_json" || r.FormValue("timestamp_granularities[]") != "segment" {
			t.Error("ASR form is missing model, language or segment timestamps")
		}
		wav, _, err := r.FormFile("file")
		if err != nil {
			t.Error(err)
			return
		}
		defer wav.Close()
		data, err := io.ReadAll(wav)
		if err != nil || len(data) != 44+32000 || string(data[:4]) != "RIFF" || binary.LittleEndian.Uint16(data[22:]) != 1 || binary.LittleEndian.Uint32(data[24:]) != 16000 || binary.LittleEndian.Uint16(data[34:]) != 16 {
			t.Error("ASR did not receive 16 kHz mono PCM16 WAV")
		}
		if requests.Add(1) == 1 {
			fmt.Fprint(w, `{"language":"japanese","text":"字幕","segments":[{"start":0.25,"end":1.5,"text":" 字幕 "},{"start":0,"end":0.25,"text":"noise","no_speech_prob":0.98}]}`)
		} else {
			fmt.Fprint(w, `{"text":"plain reply"}`)
		}
	}))
	defer server.Close()
	cfg := Config{BaseURL: server.URL + "/v1", APIKey: "test-key", Model: "whisper", Language: "ja"}
	chunk := media.SubtitlePCM{Start: 30 * time.Second, End: 31 * time.Second, Samples: make([]int16, 16000)}
	for _, want := range []Cue{
		{Start: 30250 * time.Millisecond, End: 31 * time.Second, Text: "字幕"},
		{Start: 30 * time.Second, End: 31 * time.Second, Text: "plain reply"},
	} {
		got, err := transcribe(t.Context(), server.Client(), cfg, chunk.Samples)
		if err != nil {
			t.Fatal(err)
		}
		if cues := got.cues(chunk); len(cues) != 1 || cues[0] != want {
			t.Fatalf("got %+v, want %+v", cues, want)
		}
	}
}

func TestSubtitleConfigProbeAndLLMAlignment(t *testing.T) {
	var probe, completion atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/asr/models":
			w.WriteHeader(http.StatusMethodNotAllowed)
		case "/asr/audio/transcriptions":
			if r.Header.Get("Authorization") != "Bearer asr-key" {
				_, _ = io.Copy(io.Discard, r.Body)
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			if r.FormValue("response_format") == "verbose_json" {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			if r.MultipartForm != nil {
				defer r.MultipartForm.RemoveAll()
			}
			f, _, err := r.FormFile("file")
			if err != nil {
				t.Error(err)
				return
			}
			defer f.Close()
			data, _ := io.ReadAll(f)
			if len(data) != 16044 {
				t.Errorf("probe WAV has %d bytes", len(data))
			}
			probe.Add(1)
			fmt.Fprint(w, `{"text":""}`)
		case "/llm/chat/completions":
			if r.Method != http.MethodPost || r.Header.Get("Authorization") != "Bearer asr-key" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			var request struct {
				Model    string
				Messages []struct{ Content string }
			}
			if err := json.NewDecoder(r.Body).Decode(&request); err != nil || len(request.Messages) != 2 || request.Model != "translator" {
				t.Errorf("invalid LLM request: %v", err)
				return
			}
			var input struct {
				Lines   []string
				Context []string `json:"preceding_context"`
			}
			if err := json.Unmarshal([]byte(request.Messages[1].Content), &input); err != nil {
				t.Error(err)
				return
			}
			content := `["你好"]`
			if completion.Add(1) == 2 {
				if len(input.Lines) != 2 || len(input.Context) != 2 || input.Context[1] != "previous" {
					t.Errorf("wrong batch: %+v", input)
				}
				content = "```json\n[\"第一句\",\"第二句\"]\n```"
			}
			fmt.Fprintf(w, `{"choices":[{"message":{"content":%q}}]}`, content)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	cfg := Config{BaseURL: server.URL + "/asr", APIKey: "asr-key", TranslateMode: TranslateLLM, LLMBaseURL: server.URL + "/llm", LLMModel: "translator"}.Normalized()
	if message, err := NewEngine().TestConfig(t.Context(), cfg); err != nil || !strings.Contains(message, "连接成功") || probe.Load() != 1 || completion.Load() != 1 {
		t.Fatalf("test config = %q, %v (probes %d, completions %d)", message, err, probe.Load(), completion.Load())
	}
	values, err := (translator{cfg: cfg, http: server.Client()}).translate(t.Context(), []Cue{{Text: "First"}, {Text: "已经是中文"}, {Text: "Second"}}, []string{"earlier", "previous"}, "English")
	if err != nil || len(values) != 3 || values[0] != "第一句" || values[1] != "" || values[2] != "第二句" {
		t.Fatalf("LLM alignment = %q, %v", values, err)
	}
	cfg.APIKey = ""
	if _, err := NewEngine().TestConfig(t.Context(), cfg); err == nil || !strings.Contains(err.Error(), "API Key") {
		t.Fatalf("expected actionable auth error, got %v", err)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestFreeTranslationFallbackCooldownAndCache(t *testing.T) {
	calls := make(map[string]int)
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		calls[r.URL.Host]++
		status, body := 429, ""
		if r.URL.Host == "api.mymemory.translated.net" {
			if r.URL.Query().Get("langpair") != "ja|zh-CN" {
				t.Errorf("missing detected source language: %s", r.URL.Query().Get("langpair"))
			}
			status, body = 200, `{"responseStatus":200,"responseData":{"translatedText":"你好"}}`
		}
		return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body)), Header: http.Header{"Retry-After": {"60"}}}, nil
	})}
	tr := translator{cfg: Config{TargetLang: "zh-CN"}, free: yt.New(yt.Config{HTTPClient: client})}
	for _, text := range []string{"こんにちは", "こんにちは", "おはよう"} {
		translated, err := tr.translate(t.Context(), []Cue{{Text: text}, {Text: "原字幕是中文"}}, nil, "Japanese")
		if err != nil || len(translated) != 2 || translated[0] != "你好" || translated[1] != "" {
			t.Fatalf("free translation = %q, %v", translated, err)
		}
	}
	if calls["clients5.google.com"] != 1 || calls["translate.googleapis.com"] != 1 || calls["api.mymemory.translated.net"] != 2 {
		t.Fatalf("fallback calls = %v", calls)
	}
}

type subtitleAudioFunc func(context.Context, time.Duration, time.Duration) (media.SubtitlePCM, error)

func (f subtitleAudioFunc) Read(ctx context.Context, at, length time.Duration) (media.SubtitlePCM, error) {
	return f(ctx, at, length)
}
func (subtitleAudioFunc) Close() {}

func TestVODLookAheadSkipsSilenceCancelsSeekAndReusesCues(t *testing.T) {
	blocked, cancelled := make(chan struct{}), make(chan struct{})
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			t.Error("local ASR should receive no Authorization header")
		}
		if _, err := io.Copy(io.Discard, r.Body); err != nil {
			return
		}
		n := requests.Add(1)
		if n == 2 {
			close(blocked)
			<-r.Context().Done()
			close(cancelled)
			return
		}
		fmt.Fprintf(w, `{"text":"cue %d"}`, n)
	}))
	defer server.Close()
	reads := make(chan time.Duration, 32)
	engine := subtitleEngine{openAudio: func(context.Context, StreamSource) (subtitleAudio, error) {
		return subtitleAudioFunc(func(ctx context.Context, at, length time.Duration) (media.SubtitlePCM, error) {
			reads <- at
			pcm := make([]int16, length*media.SubtitleSampleRate/time.Second)
			if at != 0 {
				for i := range pcm {
					pcm[i] = int16((i%81 - 40) * 50)
				}
			}
			return media.SubtitlePCM{Start: at, End: at + length, Samples: pcm}, ctx.Err()
		}), nil
	}}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	session, err := engine.Start(ctx, Config{BaseURL: server.URL, TranslateMode: TranslateOff}, StreamSource{Client: server.Client()}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	session.UpdatePlayhead(0, true)
	waitForSubtitle(t, ctx, func() bool { st, _, _ := session.Snapshot(12 * time.Second); return st.AheadTo == 22*time.Second })
	if requests.Load() != 1 || len(session.Cues()) != 1 {
		t.Fatalf("silence triggered ASR or missing speech: requests=%d cues=%v", requests.Load(), session.Cues())
	}
	session.UpdatePlayhead(35*time.Second, false)
	select {
	case <-blocked:
	case <-ctx.Done():
		t.Fatal("ASR request did not start after first seek")
	}
	session.UpdatePlayhead(90*time.Second, true)
	select {
	case <-cancelled:
	case <-ctx.Done():
		t.Fatal("stale ASR request survived seek")
	}
	waitForSubtitle(t, ctx, func() bool { st, _, _ := session.Snapshot(91 * time.Second); return st.AheadTo == 112*time.Second })
	session.UpdatePlayhead(0, true)
	if st, cue, ok := session.Snapshot(12 * time.Second); st.Kind != StatusRunning || !ok || cue.Text != "cue 1" {
		t.Fatalf("missing reusable cue: %+v %+v %v", st, cue, ok)
	}
	select {
	case <-time.After(100 * time.Millisecond):
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	if requests.Load() != 4 || len(reads) != 5 {
		t.Fatalf("replay made extra audio or ASR requests: reads=%d ASR=%d", len(reads), requests.Load())
	}
}

func waitForSubtitle(t *testing.T, ctx context.Context, ready func() bool) {
	t.Helper()
	ticker := time.NewTicker(5 * time.Millisecond)
	defer ticker.Stop()
	for !ready() {
		select {
		case <-ctx.Done():
			t.Fatal("timed out waiting for subtitle: ", ctx.Err())
		case <-ticker.C:
		}
	}
}

func TestConfigProbesFreeTranslationConnectivity(t *testing.T) {
	asr := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/models" {
			fmt.Fprint(w, `{"data":[{"id":"whisper-1"}]}`)
			return
		}
		http.NotFound(w, r)
	}))
	defer asr.Close()

	var freeReachable atomic.Bool
	freeClient := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if !freeReachable.Load() {
			return nil, io.ErrUnexpectedEOF
		}
		return &http.Response{
			StatusCode: http.StatusOK,
			Body:       io.NopCloser(strings.NewReader(`["你好。"]`)),
			Header:     make(http.Header),
		}, nil
	})}
	eng := subtitleEngine{freeHTTP: freeClient}

	cfgFree := Config{BaseURL: asr.URL + "/v1", TranslateMode: TranslateFree}
	if _, err := eng.TestConfig(t.Context(), cfgFree); err == nil || !strings.Contains(err.Error(), "免费翻译") {
		t.Fatalf("expected unreachable free translation error, got %v", err)
	}

	cfgOff := Config{BaseURL: asr.URL + "/v1", TranslateMode: TranslateOff}
	if msg, err := eng.TestConfig(t.Context(), cfgOff); err != nil || msg != "语音识别接口连接成功" {
		t.Fatalf("TranslateOff TestConfig = %q, %v", msg, err)
	}

	freeReachable.Store(true)
	if msg, err := eng.TestConfig(t.Context(), cfgFree); err != nil || msg != "语音识别和免费翻译连接成功" {
		t.Fatalf("reachable TranslateFree TestConfig = %q, %v", msg, err)
	}

	// Subsequent TestConfig must re-probe live connectivity rather than hitting a stale cache.
	freeReachable.Store(false)
	if _, err := eng.TestConfig(t.Context(), cfgFree); err == nil || !strings.Contains(err.Error(), "免费翻译") {
		t.Fatalf("expected second probe after outage to fail, got %v", err)
	}
}

func TestTranslateLLMWrappedJSONAndBatchMismatchFallback(t *testing.T) {
	var mode atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Messages []struct {
				Content string `json:"content"`
			} `json:"messages"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || len(req.Messages) < 2 {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		var input struct {
			Lines []string `json:"lines"`
		}
		if err := json.Unmarshal([]byte(req.Messages[1].Content), &input); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}

		var content string
		switch mode.Load() {
		case 0:
			content = "<think>Check [1, 2]</think>\nSure, here is the JSON:\n{\"translations\":[\"第一句\",\"第二句\"]}\nDone."
		case 1:
			content = "Translated lines:\n```json\n{\"lines\":[\"甲\",\"乙\"]}\n```\nHope this helps."
		case 2:
			if len(input.Lines) > 1 {
				// Simulate LLM merging 3 cues into 2 elements on a batch call.
				content = `["合并句","第三句"]`
			} else {
				content = fmt.Sprintf(`[%q]`, "译:"+input.Lines[0])
			}
		case 3:
			if len(input.Lines) > 1 {
				content = `["前缀一","前缀二"]`
			} else {
				w.WriteHeader(http.StatusTooManyRequests)
				return
			}
		}
		fmt.Fprintf(w, `{"choices":[{"message":{"content":%q}}]}`, content)
	}))
	defer server.Close()

	cfg := Config{
		BaseURL:       server.URL,
		TranslateMode: TranslateLLM,
		LLMBaseURL:    server.URL,
		LLMModel:      "test-llm",
	}.Normalized()

	got, err := translateLLM(t.Context(), server.Client(), cfg, nil, []string{"One", "Two"})
	if err != nil || len(got) != 2 || got[0] != "第一句" || got[1] != "第二句" {
		t.Fatalf("prose + object wrapper = %q, %v", got, err)
	}

	mode.Store(1)
	got, err = translateLLM(t.Context(), server.Client(), cfg, nil, []string{"A", "B"})
	if err != nil || len(got) != 2 || got[0] != "甲" || got[1] != "乙" {
		t.Fatalf("fenced lines object = %q, %v", got, err)
	}

	mode.Store(2)
	got, err = translateLLM(t.Context(), server.Client(), cfg, []string{"ctx"}, []string{"L1", "L2", "L3"})
	if err != nil || len(got) != 3 || got[0] != "译:L1" || got[1] != "译:L2" || got[2] != "译:L3" {
		t.Fatalf("per-line fallback = %q, %v", got, err)
	}

	mode.Store(3)
	got, err = translateLLM(t.Context(), server.Client(), cfg, nil, []string{"L1", "L2", "L3"})
	if err != nil || len(got) != 3 || got[0] != "前缀一" || got[1] != "前缀二" || got[2] != "" {
		t.Fatalf("prefix fallback = %q, %v", got, err)
	}
}

func TestSessionSurvivesTransientChunkErrorsAndFailsOnAuthError(t *testing.T) {
	var chunk1Attempts, chunk2Attempts atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer bad-key" {
			_, _ = io.Copy(io.Discard, r.Body)
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		f, _, err := r.FormFile("file")
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		wav, _ := io.ReadAll(f)
		f.Close()
		if r.MultipartForm != nil {
			r.MultipartForm.RemoveAll()
		}
		// Distinguish chunks by encoded marker in the first PCM sample.
		var tag int16
		if len(wav) >= 46 {
			tag = int16(binary.LittleEndian.Uint16(wav[44:46]))
		}
		switch tag {
		case 0:
			fmt.Fprint(w, `{"text":"cue-0"}`)
		case 11:
			if chunk1Attempts.Add(1) == 1 {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			fmt.Fprint(w, `{"text":"cue-11"}`)
		case 22:
			chunk2Attempts.Add(1)
			w.WriteHeader(http.StatusBadGateway)
		default:
			fmt.Fprintf(w, `{"text":"cue-%d"}`, tag)
		}
	}))
	defer server.Close()

	speechAudio := func(ctx context.Context, at, length time.Duration) (media.SubtitlePCM, error) {
		pcm := make([]int16, length*media.SubtitleSampleRate/time.Second)
		for i := range pcm {
			pcm[i] = int16((i%81 - 40) * 60)
		}
		if len(pcm) > 0 {
			pcm[0] = int16(at / time.Second)
		}
		return media.SubtitlePCM{Start: at, End: at + length, Samples: pcm}, ctx.Err()
	}

	engine := subtitleEngine{
		openAudio: func(context.Context, StreamSource) (subtitleAudio, error) {
			return subtitleAudioFunc(speechAudio), nil
		},
		retryDelay: 5 * time.Millisecond,
	}

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	session, err := engine.Start(ctx, Config{BaseURL: server.URL, APIKey: "good-key", TranslateMode: TranslateOff}, StreamSource{Client: server.Client(), Duration: 50 * time.Second}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()

	// Playhead at 0 covers [0..11s] and [11..22s]; chunk 11s fails once with 503 and recovers on retry.
	session.UpdatePlayhead(0, false)
	waitForSubtitle(t, ctx, func() bool {
		_, cue, ok := session.Snapshot(15 * time.Second)
		return ok && cue.Text == "cue-11"
	})
	if chunk1Attempts.Load() != 2 {
		t.Fatalf("expected 1 retry on chunk 11s, got %d attempts", chunk1Attempts.Load())
	}

	// Advancing to 11s brings [22..33s] inside the 15s lookahead while keeping [33..44s]
	// outside it until the next playhead advance, so the transient chunk warning is observed deterministically.
	session.UpdatePlayhead(11*time.Second, false)
	waitForSubtitle(t, ctx, func() bool {
		st, _, _ := session.Snapshot(11 * time.Second)
		return chunk2Attempts.Load() == 3 && st.Kind == StatusRunning && st.Detail != ""
	})

	// Advancing to 25s triggers chunk [33..44s], which succeeds, produces cues, and clears the warning.
	session.UpdatePlayhead(25*time.Second, false)
	waitForSubtitle(t, ctx, func() bool {
		st, cue, ok := session.Snapshot(35 * time.Second)
		return ok && cue.Text == "cue-33" && st.Kind == StatusRunning && st.Detail == ""
	})

	// Permanent 401 auth error must fail immediately without retrying.
	var authCalls atomic.Int32
	authEngine := subtitleEngine{
		openAudio: func(context.Context, StreamSource) (subtitleAudio, error) {
			return subtitleAudioFunc(func(ctx context.Context, at, length time.Duration) (media.SubtitlePCM, error) {
				authCalls.Add(1)
				return speechAudio(ctx, at, length)
			}), nil
		},
		retryDelay: 5 * time.Millisecond,
	}
	badSess, err := authEngine.Start(ctx, Config{BaseURL: server.URL, APIKey: "bad-key", TranslateMode: TranslateOff}, StreamSource{Client: server.Client()}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer badSess.Close()
	badSess.UpdatePlayhead(0, true)
	waitForSubtitle(t, ctx, func() bool {
		st, _, _ := badSess.Snapshot(0)
		return st.Kind == StatusError && strings.Contains(st.Detail, "API Key")
	})
	if authCalls.Load() != 1 {
		t.Fatalf("permanent 401 should not retry chunks, audio reads = %d", authCalls.Load())
	}
}
