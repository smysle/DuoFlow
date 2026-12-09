//go:build !linux

package core

import "errors"

// ifconfIfaces is Linux's (and Android's) fallback; net.Interfaces works elsewhere.
func ifconfIfaces() ([]lanIface, error) { return nil, errors.ErrUnsupported }
