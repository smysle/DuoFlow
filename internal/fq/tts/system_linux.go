// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

//go:build linux

package tts

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const maxPiperWalkDepth = 4

// SystemProvider synthesizes speech offline on Linux using Piper TTS.
type SystemProvider struct {
	bin       string
	modelDirs []string
	modelFile string
}

// NewSystemProvider returns the Linux offline system TTS provider backed by Piper.
func NewSystemProvider() *SystemProvider {
	return &SystemProvider{}
}

func (p *SystemProvider) ID() string { return ProviderSystem }

type piperModel struct {
	voice Voice
	path  string
}

type piperModelConfig struct {
	Language struct {
		Code string `json:"code"`
	} `json:"language"`
}

func (p *SystemProvider) resolveBin() (string, error) {
	if p != nil && strings.TrimSpace(p.bin) != "" {
		return strings.TrimSpace(p.bin), nil
	}
	if envBin := strings.TrimSpace(os.Getenv("PIPER_BIN")); envBin != "" {
		if path, err := exec.LookPath(envBin); err == nil {
			return path, nil
		}
		return "", fmt.Errorf("%w: PIPER_BIN %q not found", ErrUnavailable, envBin)
	}
	// Prefer "piper-tts" before "piper" because some Linux distributions ship
	// libratbag's gaming mouse GUI as /usr/bin/piper.
	for _, candidate := range []string{"piper-tts", "piper"} {
		if path, err := exec.LookPath(candidate); err == nil {
			return path, nil
		}
	}
	return "", fmt.Errorf("%w: piper not found in PATH (install piper-tts or set PIPER_BIN)", ErrUnavailable)
}

func (p *SystemProvider) resolveModelDirs() []string {
	if p != nil && len(p.modelDirs) > 0 {
		return p.modelDirs
	}
	var dirs []string
	seen := make(map[string]bool)
	add := func(d string) {
		d = strings.TrimSpace(d)
		if d == "" {
			return
		}
		d = filepath.Clean(d)
		if seen[d] {
			return
		}
		seen[d] = true
		dirs = append(dirs, d)
	}

	for _, envName := range []string{"PIPER_VOICES_DIR", "PIPER_MODEL_DIR"} {
		if raw := strings.TrimSpace(os.Getenv(envName)); raw != "" {
			for _, part := range filepath.SplitList(raw) {
				add(part)
			}
		}
	}

	if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
		add(filepath.Join(xdg, "piper"))
		add(filepath.Join(xdg, "piper", "voices"))
		add(filepath.Join(xdg, "piper-voices"))
	} else if home, err := os.UserHomeDir(); err == nil && home != "" {
		add(filepath.Join(home, ".local", "share", "piper"))
		add(filepath.Join(home, ".local", "share", "piper", "voices"))
		add(filepath.Join(home, ".local", "share", "piper-voices"))
	}

	add("/usr/share/piper-voices")
	add("/usr/share/piper")
	add("/usr/local/share/piper-voices")
	add("/usr/local/share/piper")
	return dirs
}

func (p *SystemProvider) discoverModels() []piperModel {
	seenID := make(map[string]bool)
	seenPath := make(map[string]bool)
	var models []piperModel

	addModelFile := func(path string) {
		if !strings.HasSuffix(strings.ToLower(path), ".onnx") {
			return
		}
		clean := filepath.Clean(path)
		if seenPath[clean] {
			return
		}
		info, err := os.Stat(clean)
		if err != nil || info.IsDir() {
			return
		}
		v := parsePiperVoice(clean)
		if v.ID == "" || seenID[v.ID] {
			return
		}
		seenPath[clean] = true
		seenID[v.ID] = true
		models = append(models, piperModel{voice: v, path: clean})
	}

	if p != nil && strings.TrimSpace(p.modelFile) != "" {
		addModelFile(strings.TrimSpace(p.modelFile))
	} else if envModel := strings.TrimSpace(os.Getenv("PIPER_MODEL")); envModel != "" {
		addModelFile(envModel)
	}

	for _, root := range p.resolveModelDirs() {
		info, err := os.Stat(root)
		if err != nil || !info.IsDir() {
			continue
		}
		_ = filepath.WalkDir(root, func(path string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return nil
			}
			rel, err := filepath.Rel(root, path)
			if err != nil {
				return nil
			}
			if d.IsDir() {
				if rel != "." {
					if strings.HasPrefix(d.Name(), ".") {
						return filepath.SkipDir
					}
					depth := strings.Count(rel, string(filepath.Separator)) + 1
					if depth > maxPiperWalkDepth {
						return filepath.SkipDir
					}
				}
				return nil
			}
			addModelFile(path)
			return nil
		})
	}

	// Sort models using the same Chinese-first Voice ordering as SortVoices.
	voices := make([]Voice, len(models))
	byID := make(map[string]piperModel, len(models))
	for i, m := range models {
		voices[i] = m.voice
		byID[m.voice.ID] = m
	}
	SortVoices(voices)
	sorted := make([]piperModel, 0, len(voices))
	for _, v := range voices {
		sorted = append(sorted, byID[v.ID])
	}
	return sorted
}

func parsePiperVoice(modelPath string) Voice {
	base := filepath.Base(modelPath)
	ext := filepath.Ext(base)
	id := strings.TrimSuffix(base, ext)
	if id == "" {
		return Voice{}
	}

	lang := readPiperConfigLang(modelPath + ".json")
	if lang == "" {
		lang = inferPiperLangFromID(id)
	}

	name := id
	if lang != "" {
		prefix := lang + "-"
		if len(id) > len(prefix) && strings.EqualFold(id[:len(prefix)], prefix) {
			name = id[len(prefix):]
		}
	}

	return Voice{
		ID:   id,
		Name: name,
		Lang: lang,
	}
}

func readPiperConfigLang(configPath string) string {
	data, err := os.ReadFile(configPath)
	if err != nil || len(data) == 0 {
		return ""
	}
	var cfg piperModelConfig
	if err := json.Unmarshal(data, &cfg); err != nil {
		return ""
	}
	return strings.TrimSpace(cfg.Language.Code)
}

func inferPiperLangFromID(id string) string {
	head, _, ok := strings.Cut(id, "-")
	if !ok || head == "" {
		return ""
	}
	// Typical Piper voice IDs start with a locale like "zh_CN" or "en_US".
	if strings.Contains(head, "_") {
		parts := strings.Split(head, "_")
		if len(parts) == 2 && len(parts[0]) >= 2 && len(parts[0]) <= 3 && len(parts[1]) >= 2 && len(parts[1]) <= 4 {
			return head
		}
	}
	return ""
}

func (p *SystemProvider) ListVoices(ctx context.Context) ([]Voice, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if _, err := p.resolveBin(); err != nil {
		return nil, err
	}
	models := p.discoverModels()
	if len(models) == 0 {
		return nil, fmt.Errorf("%w: no piper .onnx voice models found (place models in ~/.local/share/piper or set PIPER_VOICES_DIR)", ErrUnavailable)
	}
	out := make([]Voice, len(models))
	for i, m := range models {
		out[i] = m.voice
	}
	return out, nil
}

func (p *SystemProvider) resolveModelPath(voice string) (string, error) {
	v := strings.TrimSpace(voice)
	if v != "" && (strings.ContainsRune(v, filepath.Separator) || strings.HasSuffix(strings.ToLower(v), ".onnx")) {
		if info, err := os.Stat(v); err == nil && !info.IsDir() {
			return v, nil
		}
	}

	models := p.discoverModels()
	if len(models) == 0 {
		return "", fmt.Errorf("%w: no piper .onnx voice models found (place models in ~/.local/share/piper or set PIPER_VOICES_DIR)", ErrUnavailable)
	}
	if v == "" {
		return models[0].path, nil
	}

	stem := strings.TrimSuffix(v, filepath.Ext(v))
	for _, m := range models {
		if m.voice.ID == v || m.path == v {
			return m.path, nil
		}
	}
	for _, m := range models {
		if strings.EqualFold(m.voice.ID, v) || strings.EqualFold(m.voice.ID, stem) || strings.EqualFold(m.voice.Name, v) {
			return m.path, nil
		}
	}
	return "", fmt.Errorf("%w: %s", ErrVoiceNotFound, v)
}

func (p *SystemProvider) Synthesize(ctx context.Context, text string, voice string) (AudioClip, error) {
	norm := NormalizeText(text)
	if norm == "" {
		return AudioClip{}, ErrEmptyText
	}
	bin, err := p.resolveBin()
	if err != nil {
		return AudioClip{}, err
	}
	modelPath, err := p.resolveModelPath(voice)
	if err != nil {
		return AudioClip{}, err
	}

	tmp, err := os.CreateTemp("", "mydouyin-tts-*.wav")
	if err != nil {
		return AudioClip{}, fmt.Errorf("tts: create temp wav: %w", err)
	}
	tmpPath := tmp.Name()
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return AudioClip{}, err
	}
	defer func() { _ = os.Remove(tmpPath) }()

	var stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, bin, "--model", modelPath, "--output_file", tmpPath)
	cmd.Stdin = strings.NewReader(norm + "\n")
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return AudioClip{}, ctx.Err()
		}
		detail := strings.TrimSpace(stderr.String())
		if detail != "" {
			return AudioClip{}, fmt.Errorf("tts: piper failed: %s", detail)
		}
		return AudioClip{}, fmt.Errorf("tts: piper failed: %w", err)
	}

	data, err := os.ReadFile(tmpPath)
	if err != nil {
		return AudioClip{}, fmt.Errorf("tts: read synthesized wav: %w", err)
	}
	if len(data) == 0 {
		return AudioClip{}, fmt.Errorf("tts: piper produced empty audio")
	}
	return AudioClip{Data: data, Format: FormatWAV}, nil
}
