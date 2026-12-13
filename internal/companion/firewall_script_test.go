package companion

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFirewallScripts(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, "桌面 '伴侣'.exe")
	if err := os.WriteFile(exe, nil, 0600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "shortcut.exe")
	if err := os.Symlink(exe, link); err != nil {
		// Windows may require elevation to create symlinks.
		link = exe
	}
	check, err := firewallScript(link, false)
	if err != nil {
		t.Fatal(err)
	}
	allow, err := firewallScript(link, true)
	if err != nil {
		t.Fatal(err)
	}
	for _, script := range []string{check, allow} {
		if !strings.Contains(script, "$exe = "+psUTF8(exe)) || strings.Contains(script, exe) || strings.Contains(script, "LocalSubnet") {
			t.Fatal("unexpected program path or obsolete firewall rule")
		}
	}
	if !strings.Contains(check, "Get-NetFirewallAddressFilter") || !strings.Contains(check, "'Block'") || strings.Contains(check, "Remove-NetFirewallRule") {
		t.Fatal("firewall check must inspect the address scope and blocks without changing rules")
	}
	const networks = "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10,fc00::/7,fe80::/10"
	if !strings.Contains(allow, "-Program $exe -Profile Any -RemoteAddress ('"+networks+"' -split ',')") || !firewallScopeOK(networks) {
		t.Fatal("expected only the seven LAN ranges")
	}
	if !firewallScopeOK("FE80::/10,fc00::/7,100.64.0.0/255.192.0.0,169.254.0.0/16,192.168.0.0/16,172.16.0.0/255.240.0.0,10.0.0.0/255.0.0.0") {
		t.Fatal("Windows returned equivalent dotted masks in a different order")
	}
	for _, old := range []string{"LocalSubnet", "Any", "", networks + ",0.0.0.0/0", strings.Replace(networks, "10.0.0.0/8", "LocalSubnet", 1)} {
		if firewallScopeOK(old) {
			t.Errorf("accepted scope %q", old)
		}
	}
}
