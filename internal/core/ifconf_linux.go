package core

import (
	"encoding/binary"
	"net"
	"unsafe"

	"golang.org/x/sys/unix"
)

// ifconfIfaces lists the IPv4 interfaces with the SIOCGIFCONF and
// SIOCGIFFLAGS ioctls. Android 11 and later deny apps the netlink socket
// net.Interfaces reads (b/155595000), which left the phone remote's QR code
// on 127.0.0.1 (#306); these ioctls are still allowed.
func ifconfIfaces() ([]lanIface, error) {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(fd)

	// struct ifreq is the name and a union whose largest member is struct
	// ifmap: 40 bytes on 64-bit, 32 on 32-bit (armeabi-v7a boxes).
	reqSize := unix.IFNAMSIZ + max(16, 3*int(unsafe.Sizeof(uintptr(0))))
	buf := make([]byte, 64*reqSize)
	conf := struct {
		len int32
		buf unsafe.Pointer
	}{int32(len(buf)), unsafe.Pointer(&buf[0])}
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), unix.SIOCGIFCONF, uintptr(unsafe.Pointer(&conf))); errno != 0 {
		return nil, errno
	}

	var out []lanIface
	index := map[string]int{}
	for off := 0; off+reqSize <= int(conf.len); off += reqSize {
		req := buf[off : off+reqSize]
		name := unix.ByteSliceToString(req[:unix.IFNAMSIZ])
		sa := req[unix.IFNAMSIZ:]
		if binary.NativeEndian.Uint16(sa) != unix.AF_INET {
			continue
		}
		i, ok := index[name]
		if !ok {
			i = len(out)
			index[name] = i
			out = append(out, lanIface{name: name, flags: ifaceFlags(fd, name)})
		}
		ip := net.IPv4(sa[4], sa[5], sa[6], sa[7])
		out[i].addrs = append(out[i].addrs, &net.IPNet{IP: ip, Mask: net.CIDRMask(32, 32)})
	}
	return out, nil
}

// ifaceFlags reads an interface's flags; one SIOCGIFCONF listed is taken
// as up when they cannot be read.
func ifaceFlags(fd int, name string) net.Flags {
	req, err := unix.NewIfreq(name)
	if err != nil || unix.IoctlIfreq(fd, unix.SIOCGIFFLAGS, req) != nil {
		return net.FlagUp
	}
	raw := req.Uint16()
	var f net.Flags
	for bit, flag := range map[uint16]net.Flags{
		unix.IFF_UP: net.FlagUp, unix.IFF_BROADCAST: net.FlagBroadcast, unix.IFF_LOOPBACK: net.FlagLoopback,
		unix.IFF_POINTOPOINT: net.FlagPointToPoint, unix.IFF_MULTICAST: net.FlagMulticast,
	} {
		if raw&bit != 0 {
			f |= flag
		}
	}
	return f
}
