// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

//go:build linux

package tts

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeFakePiper(t *testing.T, wav []byte) (string, string) {
	t.Helper()
	dir := t.TempDir()
	wavFixture := filepath.Join(dir, "fixture.wav")
	if err := os.WriteFile(wavFixture, wav, 0o600); err != nil {
		t.Fatalf("write fixture wav: %v", err)
	}
	logPath := filepath.Join(dir, "invocation.log")
	scriptPath := filepath.Join(dir, "fake-piper.sh")
	script := `#!/bin/sh
set -eu
model=""
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --model|-m)
      model="$2"
      shift 2
      ;;
    --output_file|-f)
      out="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
stdin_text="$(cat)"
printf 'model=%s\ntext=%s\n' "$model" "$stdin_text" > "` + logPath + `"
cp "` + wavFixture + `" "$out"
`
	if err := os.WriteFile(scriptPath, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake piper: %v", err)
	}
	return scriptPath, logPath
}

func TestLinuxPiperListVoicesSortsChineseFirst(t *testing.T) {
	wav := makeSilentWAV(22050, 32)
	bin, _ := writeFakePiper(t, wav)

	modelDir := t.TempDir()
	nestedDir := filepath.Join(modelDir, "zh")
	if err := os.MkdirAll(nestedDir, 0o755); err != nil {
		t.Fatalf("mkdir nested: %v", err)
	}

	// English voice without .onnx.json (inferred from filename).
	if err := os.WriteFile(filepath.Join(modelDir, "en_US-lessac-medium.onnx"), []byte("onnx"), 0o600); err != nil {
		t.Fatalf("write en model: %v", err)
	}
	// Chinese voice with .onnx.json metadata.
	zhPath := filepath.Join(nestedDir, "zh_CN-huayan-medium.onnx")
	if err := os.WriteFile(zhPath, []byte("onnx"), 0o600); err != nil {
		t.Fatalf("write zh model: %v", err)
	}
	if err := os.WriteFile(zhPath+".json", []byte(`{"language":{"code":"zh_CN"}}`), 0o600); err != nil {
		t.Fatalf("write zh config: %v", err)
	}

	p := &SystemProvider{
		bin:       bin,
		modelDirs: []string{modelDir},
	}

	voices, err := p.ListVoices(context.Background())
	if err != nil {
		t.Fatalf("ListVoices: %v", err)
	}
	if len(voices) != 2 {
		t.Fatalf("len(voices) = %d, want 2: %+v", len(voices), voices)
	}
	if voices[0].ID != "zh_CN-huayan-medium" || voices[0].Name != "huayan-medium" || voices[0].Lang != "zh_CN" {
		t.Errorf("unexpected voices[0]: %+v", voices[0])
	}
	if voices[1].ID != "en_US-lessac-medium" || voices[1].Name != "lessac-medium" || voices[1].Lang != "en_US" {
		t.Errorf("unexpected voices[1]: %+v", voices[1])
	}
}

func TestLinuxPiperSynthesizeDefaultExplicitAndDirectPath(t *testing.T) {
	wav := makeSilentWAV(22050, 64)
	bin, logPath := writeFakePiper(t, wav)

	modelDir := t.TempDir()
	enPath := filepath.Join(modelDir, "en_US-lessac-medium.onnx")
	zhPath := filepath.Join(modelDir, "zh_CN-huayan-medium.onnx")
	if err := os.WriteFile(enPath, []byte("onnx"), 0o600); err != nil {
		t.Fatalf("write en model: %v", err)
	}
	if err := os.WriteFile(zhPath, []byte("onnx"), 0o600); err != nil {
		t.Fatalf("write zh model: %v", err)
	}

	p := &SystemProvider{
		bin:       bin,
		modelDirs: []string{modelDir},
	}

	// Default voice selects Chinese-first model.
	clip, err := p.Synthesize(context.Background(), "  你好，\u3000世界  ", "")
	if err != nil {
		t.Fatalf("Synthesize default: %v", err)
	}
	if clip.Format != FormatWAV || !bytes.Equal(clip.Data, wav) {
		t.Fatalf("unexpected clip: fmt=%q len=%d", clip.Format, len(clip.Data))
	}
	logBytes, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("read log: %v", err)
	}
	if !strings.Contains(string(logBytes), "model="+zhPath) || !strings.Contains(string(logBytes), "text=你好， 世界") {
		t.Errorf("unexpected piper invocation:\n%s", string(logBytes))
	}

	// Explicit voice ID selects English model.
	if _, err := p.Synthesize(context.Background(), "hello", "en_US-lessac-medium"); err != nil {
		t.Fatalf("Synthesize explicit: %v", err)
	}
	logBytes, _ = os.ReadFile(logPath)
	if !strings.Contains(string(logBytes), "model="+enPath) {
		t.Errorf("expected en model in invocation:\n%s", string(logBytes))
	}

	// Direct .onnx file path works even outside modelDirs.
	customDir := t.TempDir()
	customModel := filepath.Join(customDir, "custom.onnx")
	if err := os.WriteFile(customModel, []byte("onnx"), 0o600); err != nil {
		t.Fatalf("write custom model: %v", err)
	}
	if _, err := p.Synthesize(context.Background(), "hello", customModel); err != nil {
		t.Fatalf("Synthesize direct path: %v", err)
	}
	logBytes, _ = os.ReadFile(logPath)
	if !strings.Contains(string(logBytes), "model="+customModel) {
		t.Errorf("expected custom model in invocation:\n%s", string(logBytes))
	}

	// Unknown voice returns ErrVoiceNotFound.
	if _, err := p.Synthesize(context.Background(), "hello", "no-such-voice"); !errors.Is(err, ErrVoiceNotFound) {
		t.Fatalf("expected ErrVoiceNotFound, got %v", err)
	}

	// Empty text returns ErrEmptyText.
	if _, err := p.Synthesize(context.Background(), "   \u3000 ", ""); !errors.Is(err, ErrEmptyText) {
		t.Fatalf("expected ErrEmptyText, got %v", err)
	}
}

func TestLinuxPiperUnavailableErrors(t *testing.T) {
	t.Setenv("PIPER_BIN", "/nonexistent/piper-binary-for-test")
	t.Setenv("PIPER_MODEL", "")
	t.Setenv("PIPER_VOICES_DIR", "")
	t.Setenv("PIPER_MODEL_DIR", "")

	p := NewSystemProvider()
	if _, err := p.ListVoices(context.Background()); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("ListVoices missing binary: got %v, want ErrUnavailable", err)
	}
	if _, err := p.Synthesize(context.Background(), "hello", ""); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Synthesize missing binary: got %v, want ErrUnavailable", err)
	}

	// Binary exists, but no models found -> ErrUnavailable.
	wav := makeSilentWAV(22050, 16)
	bin, _ := writeFakePiper(t, wav)
	emptyDir := t.TempDir()
	pNoModels := &SystemProvider{
		bin:       bin,
		modelDirs: []string{emptyDir},
	}
	if _, err := pNoModels.ListVoices(context.Background()); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("ListVoices missing models: got %v, want ErrUnavailable", err)
	}
	if _, err := pNoModels.Synthesize(context.Background(), "hello", ""); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Synthesize missing models: got %v, want ErrUnavailable", err)
	}
}
