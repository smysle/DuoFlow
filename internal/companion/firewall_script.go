package companion

import (
	"encoding/base64"
	"fmt"
	"net"
	"path/filepath"
	"strings"
)

const firewallRule = "MyDouyin 客厅伴侣"
const firewallNetworks = "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10,fc00::/7,fe80::/10"

// Use the same resolved program path for the check and the elevated command.
// Encode it so quotes and non-ASCII characters never enter PowerShell syntax.
func firewallScript(exe string, allow bool) (string, error) {
	path, err := filepath.EvalSymlinks(exe)
	if err != nil {
		return "", err
	}
	vars := fmt.Sprintf("$exe = %s\n$rule = %s\n", psUTF8(path), psUTF8(firewallRule))
	if allow {
		return vars + `$ErrorActionPreference = 'Stop'
try {
  Get-NetFirewallApplicationFilter -Program $exe -ErrorAction SilentlyContinue | Get-NetFirewallRule | Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' } | Remove-NetFirewallRule
  Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  New-NetFirewallRule -DisplayName $rule -Direction Inbound -Action Allow -Program $exe -Profile Any -RemoteAddress ('` + firewallNetworks + `' -split ',') | Out-Null
  exit 0
} catch { exit 1 }`, nil
	}
	return vars + `$rules = @(Get-NetFirewallApplicationFilter -Program $exe -ErrorAction SilentlyContinue | Get-NetFirewallRule | Where-Object { $_.Direction -eq 'Inbound' -and $_.Enabled -eq 'True' })
if ($rules | Where-Object { $_.Action -eq 'Block' }) { 'blocked' }
else {
  $scopes = @($rules | Where-Object { $_.Action -eq 'Allow' -and $_.DisplayName -eq $rule -and $_.Profile -eq 'Any' } | Get-NetFirewallAddressFilter | ForEach-Object { $_.RemoteAddress -join ',' })
  'scopes=' + ($scopes -join ';')
}`, nil
}

// Windows can report IPv4 masks in dotted notation. An old LocalSubnet rule
// must offer the user an upgrade even if its display name already matches.
func firewallScopeOK(scope string) bool {
	actual := strings.Split(scope, ",")
	want := strings.Split(firewallNetworks, ",")
	if len(actual) != len(want) {
		return false
	}
	seen := make(map[string]bool)
	for _, s := range actual {
		seen[strings.ToLower(s)] = true
	}
	for _, cidr := range want {
		if seen[cidr] {
			continue
		}
		ip, subnet, _ := net.ParseCIDR(cidr)
		if ip.To4() == nil || !seen[ip.String()+"/"+net.IP(subnet.Mask).String()] {
			return false
		}
	}
	return true
}

func psUTF8(s string) string {
	return "[System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('" + base64.StdEncoding.EncodeToString([]byte(s)) + "'))"
}
