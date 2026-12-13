package companion

import "net"

// LANInterface keeps addresses alongside the interface because Interface.Addrs
// needs the same netlink access as net.Interfaces on Android.
type LANInterface struct {
	net.Interface
	IPv4 []*net.IPNet
}

// RouteIPv4 asks the kernel which source address it would use, without sending data.
func RouteIPv4() net.IP {
	c, err := net.Dial("udp4", "223.5.5.5:53")
	if err != nil {
		return nil
	}
	defer c.Close()
	return c.LocalAddr().(*net.UDPAddr).IP.To4()
}

// LocalInterfaces lists active IPv4 interfaces for discovery and the phone remote.
func LocalInterfaces() []LANInterface {
	return localInterfaces(net.Interfaces, ifconfIfaces, RouteIPv4)
}

func localInterfaces(list func() ([]net.Interface, error), ioctl func() ([]LANInterface, error), route func() net.IP) []LANInterface {
	var ifaces []LANInterface
	all, _ := list()
	for _, iface := range all {
		entry := LANInterface{Interface: iface}
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			if n, ok := addr.(*net.IPNet); ok && n.IP.To4() != nil {
				entry.IPv4 = append(entry.IPv4, n)
			}
		}
		ifaces = append(ifaces, entry)
	}
	if active := activeIPv4(ifaces); len(active) > 0 {
		return active
	}
	// Android 11+ can deny either the interface list or the address lookup.
	ifaces, _ = ioctl()
	if active := activeIPv4(ifaces); len(active) > 0 {
		return active
	}
	if ip := route(); isLANIPv4(ip) {
		return []LANInterface{{
			Interface: net.Interface{Name: "route", Flags: net.FlagUp | net.FlagBroadcast},
			IPv4:      []*net.IPNet{{IP: ip, Mask: net.CIDRMask(24, 32)}},
		}}
	}
	return nil
}

func activeIPv4(ifaces []LANInterface) []LANInterface {
	out := ifaces[:0]
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
			continue
		}
		for _, n := range iface.IPv4 {
			if n.IP.IsGlobalUnicast() {
				out = append(out, iface)
				break
			}
		}
	}
	return out
}
