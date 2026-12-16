//go:build ios

// Command ioscore is libduoflow_core.a (packaged as DuoFlowCore.xcframework),
// the DuoFlow iOS / iPhone Duo app's in-process Go core. Six C functions start,
// stop, trim, suspend, resume, and free return strings for internal/core inside
// the SwiftUI host process. Build with scripts/build-ios-core.sh (-buildmode=c-archive).
package main

/*
#include <stdlib.h>
*/
import "C"

import "unsafe"

//export DuoFlowStartCore
func DuoFlowStartCore(dataDir, cacheDir, configJSON *C.char) *C.char {
	var d, c, cfg string
	if dataDir != nil {
		d = C.GoString(dataDir)
	}
	if cacheDir != nil {
		c = C.GoString(cacheDir)
	}
	if configJSON != nil {
		cfg = C.GoString(configJSON)
	}
	return C.CString(startCore(d, c, cfg))
}

//export DuoFlowStopCore
func DuoFlowStopCore() {
	stopCore()
}

//export DuoFlowTrimMemory
func DuoFlowTrimMemory(level C.int) {
	trimMemory(int(level))
}

//export DuoFlowTrimKeeping
func DuoFlowTrimKeeping(level C.int, playingID *C.char) {
	trimKeeping(int(level), C.GoString(playingID))
}

//export DuoFlowSuspendCore
func DuoFlowSuspendCore() {
	suspendCore()
}

//export DuoFlowResumeCore
func DuoFlowResumeCore() *C.char {
	return C.CString(resumeCore())
}

//export DuoFlowFreeString
func DuoFlowFreeString(s *C.char) {
	if s != nil {
		C.free(unsafe.Pointer(s))
	}
}
