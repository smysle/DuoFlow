//go:build !linux

package companion

import "errors"

// ifconfIfaces is Linux's (and Android's) fallback; net.Interfaces works elsewhere.
func ifconfIfaces() ([]LANInterface, error) { return nil, errors.ErrUnsupported }
