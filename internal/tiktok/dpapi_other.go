//go:build !windows

package tiktok

func defaultCookieProtector() CookieProtector {
	return nil
}
