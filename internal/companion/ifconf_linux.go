package companion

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
func ifconfIfaces() ([]LANInterface, error) {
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

	var out []LANInterface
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
			iface := net.Interface{Name: name, Flags: ifaceFlags(fd, name)}
			if r, err := unix.NewIfreq(name); err == nil && unix.IoctlIfreq(fd, unix.SIOCGIFINDEX, r) == nil {
				iface.Index = int(r.Uint32())
			}
			out = append(out, LANInterface{Interface: iface})
		}
		ip := net.IPv4(sa[4], sa[5], sa[6], sa[7])
		// SIOCGIFCONF returns addresses only. A /32 placeholder would disable discovery.
		mask := net.CIDRMask(24, 32)
		if r, err := unix.NewIfreq(name); err == nil && unix.IoctlIfreq(fd, unix.SIOCGIFNETMASK, r) == nil {
			if m, err := r.Inet4Addr(); err == nil {
				mask = net.IPMask(m)
			}
		}
		out[i].IPv4 = append(out[i].IPv4, &net.IPNet{IP: ip, Mask: mask})
	}
	return out, nil
}

// ifaceFlags reads an interface's flags; one SIOCGIFCONF listed is taken
// as up when they cannot be read.
func ifaceFlags(fd int, name string) net.Flags {
	req, err := unix.NewIfreq(name)
	if err != nil || unix.IoctlIfreq(fd, unix.SIOCGIFFLAGS, req) != nil {
		return net.FlagUp | net.FlagBroadcast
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
