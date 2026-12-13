package companion

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"unicode/utf16"
)

// FirewallAllowed checks the private-network rule and any overriding inbound
// block left by a dismissed Windows Firewall prompt. It needs no elevation.
func FirewallAllowed(ctx context.Context) (bool, error) {
	exe, err := os.Executable()
	if err != nil {
		return false, err
	}
	script, err := firewallScript(exe, false)
	if err != nil {
		return false, err
	}
	out, err := runPowerShell(ctx, script)
	if err != nil {
		return false, err
	}
	if out == "blocked" {
		return false, nil
	}
	if scopes, ok := strings.CutPrefix(out, "scopes="); ok {
		for scope := range strings.SplitSeq(scopes, ";") {
			if firewallScopeOK(scope) {
				return true, nil
			}
		}
		return false, nil
	}
	return false, fmt.Errorf("companion: firewall check: %s", out)
}

// errFirewallDeclined is a UAC prompt the user said no to.
var errFirewallDeclined = errors.New("没有获得管理员授权")

// AllowFirewall adds firewallRule for this program, and removes the
// inbound block rules that name it, from a PowerShell run as
// administrator: Windows shows its UAC prompt for it.
func AllowFirewall(ctx context.Context) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	admin, err := firewallScript(exe, true)
	if err != nil {
		return err
	}
	out, err := runPowerShell(ctx, fmt.Sprintf(`try {
  $ps = %s
  $p = Start-Process -FilePath $ps -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ArgumentList '-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand','%s'
  'exit ' + $p.ExitCode
} catch { 'declined' }`, psUTF8(powerShellPath()), encodePowerShell(admin)))
	if err != nil {
		return err
	}
	switch out {
	case "exit 0":
		return nil
	case "declined":
		return errFirewallDeclined
	}
	return fmt.Errorf("companion: adding the firewall rule: %s", out)
}

func powerShellPath() string {
	root := os.Getenv("SystemRoot")
	if root == "" {
		root = `C:\Windows`
	}
	return filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
}

// runPowerShell runs script with no window and returns the last line it
// printed.
func runPowerShell(ctx context.Context, script string) (string, error) {
	cmd := exec.CommandContext(ctx, powerShellPath(), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
		"-EncodedCommand", encodePowerShell(script))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: 0x08000000} // CREATE_NO_WINDOW
	out, err := cmd.Output()
	lines := strings.Split(strings.TrimSpace(string(bytes.ReplaceAll(out, []byte("\r"), nil))), "\n")
	if last := strings.TrimSpace(lines[len(lines)-1]); last != "" {
		return last, nil
	}
	if err != nil {
		return "", fmt.Errorf("companion: PowerShell: %w", err)
	}
	return "", errors.New("companion: PowerShell printed nothing")
}

func encodePowerShell(script string) string {
	u := utf16.Encode([]rune(script))
	b := make([]byte, 2*len(u))
	for i, r := range u {
		b[2*i], b[2*i+1] = byte(r), byte(r>>8)
	}
	return base64.StdEncoding.EncodeToString(b)
}
