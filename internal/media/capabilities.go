package media

import "sync/atomic"

var iosAV1Hardware atomic.Bool

// SetAV1Hardware records whether the host iOS device supports hardware AV1
// decoding (e.g. from Swift's VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)).
// On non-iOS platforms this value is unused because each OS probes its own
// hardware decoder.
func SetAV1Hardware(supported bool) {
	iosAV1Hardware.Store(supported)
}
