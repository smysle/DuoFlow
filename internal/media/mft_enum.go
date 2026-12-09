package media

import (
	"encoding/binary"
	"runtime"
	"unsafe"
)

type mfGUID struct {
	Data1 uint32
	Data2 uint16
	Data3 uint16
	Data4 [8]byte
}

// MFTEnumEx in mfapi.h takes its 16-byte category GUID by value. Windows x64
// passes a 16-byte-aligned caller copy pointer in RCX, while Windows ARM64
// splits 16-byte composites across X0 and X1 and shifts the remaining five
// parameters into X2 through X6.
func callMFTEnumExForArch(
	goarch string,
	call func(a ...uintptr) (uintptr, uintptr, error),
	category mfGUID,
	flags uintptr,
	input unsafe.Pointer,
	output unsafe.Pointer,
	activates *uintptr,
	count *uint32,
) uintptr {
	const eNotImpl uintptr = 0x80004001
	var hr uintptr
	switch goarch {
	case "amd64":
		var storage [31]byte
		base := unsafe.Pointer(&storage[0])
		aligned := unsafe.Add(base, -uintptr(base)&15)
		*(*mfGUID)(aligned) = category
		hr, _, _ = call(
			uintptr(aligned),
			flags,
			uintptr(input),
			uintptr(output),
			uintptr(unsafe.Pointer(activates)),
			uintptr(unsafe.Pointer(count)),
		)
		runtime.KeepAlive(&storage)
	case "arm64":
		lo := uint64(category.Data1) | uint64(category.Data2)<<32 | uint64(category.Data3)<<48
		hi := binary.LittleEndian.Uint64(category.Data4[:])
		hr, _, _ = call(
			uintptr(lo),
			uintptr(hi),
			flags,
			uintptr(input),
			uintptr(output),
			uintptr(unsafe.Pointer(activates)),
			uintptr(unsafe.Pointer(count)),
		)
	default:
		return eNotImpl
	}
	runtime.KeepAlive(input)
	runtime.KeepAlive(output)
	runtime.KeepAlive(activates)
	runtime.KeepAlive(count)
	return hr
}
