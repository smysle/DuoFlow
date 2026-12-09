package deploy_test

import (
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
)

type dockerStage struct {
	from         string
	instructions []string
}

func parseDockerfile(t *testing.T, raw string) (preamble []string, stages []dockerStage) {
	t.Helper()
	var logical []string
	var buf strings.Builder
	for _, line := range strings.Split(raw, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if strings.HasSuffix(trimmed, `\`) {
			buf.WriteString(strings.TrimSpace(strings.TrimSuffix(trimmed, `\`)))
			buf.WriteByte(' ')
			continue
		}
		buf.WriteString(trimmed)
		logical = append(logical, strings.TrimSpace(buf.String()))
		buf.Reset()
	}
	if buf.Len() > 0 {
		logical = append(logical, strings.TrimSpace(buf.String()))
	}

	for _, inst := range logical {
		upper := strings.ToUpper(inst)
		if strings.HasPrefix(upper, "FROM ") {
			stages = append(stages, dockerStage{from: inst})
			continue
		}
		if len(stages) == 0 {
			preamble = append(preamble, inst)
		} else {
			stages[len(stages)-1].instructions = append(stages[len(stages)-1].instructions, inst)
		}
	}
	return preamble, stages
}

func readRepoFile(t *testing.T, rel string) string {
	t.Helper()
	b, err := os.ReadFile(rel)
	if err != nil {
		t.Fatalf("read %s: %v", rel, err)
	}
	return string(b)
}

func TestDockerfileInvariants(t *testing.T) {
	goMod := readRepoFile(t, filepath.Join("..", "go.mod"))
	goVerMatch := regexp.MustCompile(`(?m)^go\s+(\d+\.\d+)`).FindStringSubmatch(goMod)
	if len(goVerMatch) < 2 {
		t.Fatalf("could not parse Go version from ../go.mod")
	}
	wantGoSeries := goVerMatch[1]

	dockerfile := readRepoFile(t, filepath.Join("..", "Dockerfile"))
	preamble, stages := parseDockerfile(t, dockerfile)
	if len(stages) < 2 {
		t.Fatalf("Dockerfile must use multi-stage build (got %d stages)", len(stages))
	}

	preambleJoined := strings.Join(preamble, "\n")
	if !strings.Contains(preambleJoined, "ARG GO_IMAGE=golang:"+wantGoSeries) {
		t.Errorf("Dockerfile GO_IMAGE default must match go.mod series %s (got preamble: %s)", wantGoSeries, preambleJoined)
	}
	if !strings.Contains(preambleJoined, "ARG RUNTIME_IMAGE=eclipse-temurin:21-jre") {
		t.Errorf("Dockerfile RUNTIME_IMAGE must default to eclipse-temurin:21-jre* for TVBox T3 engine")
	}

	builder := stages[0]
	if !strings.Contains(builder.from, "--platform=$BUILDPLATFORM") {
		t.Errorf("builder stage FROM must pin --platform=$BUILDPLATFORM for multi-arch cross-builds: %s", builder.from)
	}
	var builtCompanion bool
	for _, inst := range builder.instructions {
		if strings.HasPrefix(strings.ToUpper(inst), "RUN ") && strings.Contains(inst, "go build") {
			if !strings.Contains(inst, "CGO_ENABLED=0") {
				t.Errorf("builder go build must enforce CGO_ENABLED=0: %s", inst)
			}
			if !strings.Contains(inst, "TARGETOS") || !strings.Contains(inst, "TARGETARCH") {
				t.Errorf("builder go build must forward TARGETOS and TARGETARCH for linux/amd64 and linux/arm64: %s", inst)
			}
			if !strings.Contains(inst, "./cmd/mydouyin-companion") {
				t.Errorf("builder go build must target ./cmd/mydouyin-companion: %s", inst)
			}
			builtCompanion = true
		}
	}
	if !builtCompanion {
		t.Errorf("builder stage missing `go build` for ./cmd/mydouyin-companion")
	}

	runtimeStage := stages[len(stages)-1]
	var (
		lastUser       string
		hasDataVolume  bool
		hasHealthcheck bool
		hasEntrypoint  bool
		exposedPorts   = map[string]bool{}
		envLines       []string
	)
	for _, inst := range runtimeStage.instructions {
		fields := strings.Fields(inst)
		if len(fields) == 0 {
			continue
		}
		switch strings.ToUpper(fields[0]) {
		case "USER":
			if len(fields) >= 2 {
				lastUser = fields[1]
			}
		case "VOLUME":
			if strings.Contains(inst, "/data") {
				hasDataVolume = true
			}
		case "EXPOSE":
			for _, p := range fields[1:] {
				exposedPorts[p] = true
			}
		case "ENV":
			envLines = append(envLines, inst)
		case "HEALTHCHECK":
			if strings.Contains(inst, "127.0.0.1:43221/healthz") || strings.Contains(inst, "localhost:43221/healthz") {
				hasHealthcheck = true
			}
		case "ENTRYPOINT":
			if strings.Contains(inst, "/usr/local/bin/mydouyin-companion") {
				hasEntrypoint = true
			}
		}
	}

	if lastUser == "" {
		t.Fatalf("runtime stage missing USER instruction")
	}
	userPrincipal := strings.Split(lastUser, ":")[0]
	if userPrincipal == "root" || userPrincipal == "0" {
		t.Errorf("runtime stage USER must be non-root, got %q", lastUser)
	}
	if !hasDataVolume {
		t.Errorf("runtime stage must declare VOLUME for /data")
	}
	for _, wantPort := range []string{"43220/tcp", "43219/udp", "43221/tcp"} {
		if !exposedPorts[wantPort] {
			t.Errorf("runtime stage missing EXPOSE %s (got %v)", wantPort, exposedPorts)
		}
	}
	envJoined := strings.Join(envLines, " ")
	for _, wantEnv := range []string{
		"MYDOUYIN_DATA_DIR=/data",
		"MYDOUYIN_COMPANION_PORT=43220",
		"MYDOUYIN_ADMIN_ADDR=0.0.0.0:43221",
	} {
		if !strings.Contains(envJoined, wantEnv) {
			t.Errorf("runtime stage ENV missing %q (got %q)", wantEnv, envJoined)
		}
	}
	if !hasHealthcheck {
		t.Errorf("runtime stage missing HEALTHCHECK probing http://127.0.0.1:43221/healthz")
	}
	if !hasEntrypoint {
		t.Errorf("runtime stage missing ENTRYPOINT [\"/usr/local/bin/mydouyin-companion\"]")
	}
}

func TestDockerignoreInvariants(t *testing.T) {
	raw := readRepoFile(t, filepath.Join("..", ".dockerignore"))
	var patterns []string
	for _, line := range strings.Split(raw, "\n") {
		p := strings.TrimSpace(line)
		if p == "" || strings.HasPrefix(p, "#") {
			continue
		}
		p = strings.TrimSuffix(p, "/")
		patterns = append(patterns, p)
	}

	required := []string{
		".git",
		".github",
		".alma",
		".artideck",
		".wrangler",
		"build.noindex",
		"tv",
		"docs",
		"ref",
		"testdata",
		"*.dmg",
		"*.exe",
		"*.apk",
		"*.tar.gz",
		"*.delta",
		"*.deb",
		"*.rpm",
	}
	for _, req := range required {
		if !slices.Contains(patterns, req) {
			t.Errorf(".dockerignore must exclude %q", req)
		}
		if slices.Contains(patterns, "!"+req) {
			t.Errorf(".dockerignore must not re-include %q", req)
		}
	}

	mustKeep := []string{"cmd", "internal", "go.mod", "go.sum"}
	for _, keep := range mustKeep {
		if slices.Contains(patterns, keep) {
			t.Errorf(".dockerignore must not exclude Go build input %q", keep)
		}
	}
}

func TestDockerComposeAndGuideInvariants(t *testing.T) {
	composeRaw := readRepoFile(t, filepath.Join("..", "docker-compose.yml"))
	var activeLines []string
	for _, line := range strings.Split(composeRaw, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if idx := strings.Index(trimmed, " #"); idx >= 0 {
			trimmed = strings.TrimSpace(trimmed[:idx])
		}
		activeLines = append(activeLines, trimmed)
	}
	active := strings.Join(activeLines, "\n")

	for _, needle := range []string{
		"43220:43220/tcp",
		"43219:43219/udp",
		"43221:43221/tcp",
		"./data:/data",
		"MYDOUYIN_ADMIN_TOKEN",
		"MYDOUYIN_SERVER_NAME",
		"restart: unless-stopped",
	} {
		if !strings.Contains(active, needle) {
			t.Errorf("docker-compose.yml active config missing %q", needle)
		}
	}
	for _, commentHint := range []string{
		"127.0.0.1:43221:43221",
		"network_mode: host",
	} {
		if !strings.Contains(composeRaw, commentHint) {
			t.Errorf("docker-compose.yml must document %q", commentHint)
		}
	}

	guide := readRepoFile(t, "README.md")
	for _, topic := range []string{
		"docker compose",
		"docker run",
		"MYDOUYIN_ADMIN_TOKEN",
		"/data/admin-token",
		"43220",
		"43219",
		"43221",
		"JRE 21",
		"手动输入地址",
	} {
		if !strings.Contains(guide, topic) {
			t.Errorf("deploy/README.md missing required operational guidance for %q", topic)
		}
	}
}

func TestDocsDirectoryHasNoMarkdownAdditions(t *testing.T) {
	docsDir := filepath.Join("..", "docs")
	err := filepath.WalkDir(docsDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if !d.IsDir() && strings.EqualFold(filepath.Ext(d.Name()), ".md") {
			t.Errorf("docs/ is deployed directly to Cloudflare Pages and must not contain markdown files: %s", path)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk ../docs: %v", err)
	}

	if _, err := exec.LookPath("git"); err == nil {
		if _, statErr := os.Stat(filepath.Join("..", ".git")); statErr == nil {
			out, gitErr := exec.Command("git", "-C", "..", "status", "--porcelain", "--untracked-files=all", "--", "docs").Output()
			if gitErr != nil {
				t.Fatalf("git status docs: %v", gitErr)
			}
			for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
				line = strings.TrimSpace(line)
				if line == "" {
					continue
				}
				if strings.HasSuffix(strings.ToLower(line), ".md") {
					t.Errorf("untracked or modified markdown file in docs/: %s", line)
				}
			}
		}
	}
}
