//go:build ios

package media

// On iOS the Swift host owns AVPlayer directly and plays what the loopback
// proxy serves. GOOS=ios matches the darwin build constraint, so macOS desktop
// AppKit/purego files exclude ios while this file provides AVPlayer-tuned live
// pacing and pure-Go hardware capability hooks (zero CGO in internal/media).

const (
	fragStartBack = 2000 // ms
	fragStartHold = 2000 // ms
)

// SupportsHEVCHardware reports true: every iOS 17+ device (A10+) decodes HEVC
// in hardware via VideoToolbox.
func SupportsHEVCHardware() bool { return true }

// SupportsAV1Hardware reports whether the host device registered hardware AV1
// decode support via SetAV1Hardware (A17 Pro / iPhone 15 Pro+ / iPhone Duo).
func SupportsAV1Hardware() bool { return iosAV1Hardware.Load() }
