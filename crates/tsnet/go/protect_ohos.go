//go:build ohos

package main

/*
#include <net/if.h>
#include <netinet/in.h>
#include <network/netmanager/net_connection.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static int cts_if_flags(const char *name, unsigned int *flags) {
	int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	if (fd < 0) {
		return -1;
	}
	struct ifreq ifr;
	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, name, IFNAMSIZ - 1);
	int rc = ioctl(fd, SIOCGIFFLAGS, &ifr);
	if (rc == 0) {
		*flags = (unsigned int)ifr.ifr_flags;
	}
	close(fd);
	return rc;
}
*/
import "C"

import (
	"fmt"
	"net"
	"syscall"
	"unsafe"

	"github.com/metacubex/tailscale/net/netmon"
	"github.com/metacubex/tailscale/net/netns"
)

func installPlatform() {
	netns.SetAndroidProtectFunc(protectAny)
	netmon.RegisterInterfaceGetter(interfaces)
}

// interfaces lists the active networks through the HarmonyOS NDK. The platform's getifaddrs
// reads the netlink tables an app may not open, while the NDK asks the connection service the
// app already reaches. The NDK lists no loopback, so it is added here.
func interfaces() ([]netmon.Interface, error) {
	var handles C.NetConn_NetHandleList
	if rc := C.OH_NetConn_GetAllNets(&handles); rc != 0 {
		return nil, fmt.Errorf("net_connection: OH_NetConn_GetAllNets: %d", int(rc))
	}
	var out []netmon.Interface
	byName := map[string]int{}
	byID := map[C.int32_t]string{}
	var firstErr error
	for i := 0; i < int(handles.netHandleListSize) && i < C.NETCONN_MAX_NET_SIZE; i++ {
		handle := handles.netHandles[i]
		var props C.NetConn_ConnectionProperties
		if rc := C.OH_NetConn_GetConnectionProperties(&handle, &props); rc != 0 {
			if firstErr == nil {
				firstErr = fmt.Errorf("net_connection: OH_NetConn_GetConnectionProperties: %d", int(rc))
			}
			continue
		}
		name := C.GoString(&props.ifaceName[0])
		if name == "" {
			continue
		}
		byID[handle.netId] = name
		at, seen := byName[name]
		if !seen {
			at = len(out)
			byName[name] = at
			out = append(out, netmon.Interface{Interface: &net.Interface{
				Index: ifIndex(name),
				Name:  name,
				MTU:   int(props.mtu),
				Flags: ifFlags(name),
			}, AltAddrs: []net.Addr{}})
		}
		for j := 0; j < int(props.netAddrListSize) && j < C.NETCONN_MAX_ADDR_SIZE; j++ {
			addr := &props.netAddrList[j]
			ip := net.ParseIP(C.GoString(&addr.address[0]))
			if ip == nil {
				continue
			}
			if ip4 := ip.To4(); ip4 != nil {
				ip = ip4
			}
			bits := int(addr.prefixlen)
			if bits < 0 || bits > len(ip)*8 {
				continue
			}
			out[at].AltAddrs = append(out[at].AltAddrs, &net.IPNet{
				IP:   ip,
				Mask: net.CIDRMask(bits, len(ip)*8),
			})
		}
	}
	if len(out) == 0 && firstErr != nil {
		return nil, firstErr
	}
	var def C.NetConn_NetHandle
	var defaultIf string
	if C.OH_NetConn_GetDefaultNet(&def) == 0 {
		defaultIf = byID[def.netId]
	}
	if _, ok := byName["lo"]; !ok {
		out = append(out, netmon.Interface{Interface: &net.Interface{
			Index: ifIndex("lo"),
			Name:  "lo",
			MTU:   65536,
			Flags: net.FlagUp | net.FlagLoopback | net.FlagRunning,
		}, AltAddrs: []net.Addr{
			&net.IPNet{IP: net.IPv4(127, 0, 0, 1), Mask: net.CIDRMask(8, 32)},
			&net.IPNet{IP: net.IPv6loopback, Mask: net.CIDRMask(128, 128)},
		}})
	}
	// netmon has no HarmonyOS link notification, so the getter carries the default route.
	netmon.UpdateLastKnownDefaultRouteInterface(defaultIf)
	return out, nil
}

func ifIndex(name string) int {
	cs := C.CString(name)
	defer C.free(unsafe.Pointer(cs))
	return int(C.if_nametoindex(cs))
}

func ifFlags(name string) net.Flags {
	cs := C.CString(name)
	defer C.free(unsafe.Pointer(cs))
	var raw C.uint
	if C.cts_if_flags(cs, &raw) != 0 {
		return net.FlagUp | net.FlagRunning
	}
	return linkFlags(uint32(raw))
}

func linkFlags(raw uint32) net.Flags {
	var flags net.Flags
	for _, pair := range [...]struct {
		raw  uint32
		flag net.Flags
	}{
		{syscall.IFF_UP, net.FlagUp},
		{syscall.IFF_BROADCAST, net.FlagBroadcast},
		{syscall.IFF_LOOPBACK, net.FlagLoopback},
		{syscall.IFF_POINTOPOINT, net.FlagPointToPoint},
		{syscall.IFF_MULTICAST, net.FlagMulticast},
		{syscall.IFF_RUNNING, net.FlagRunning},
	} {
		if raw&pair.raw != 0 {
			flags |= pair.flag
		}
	}
	return flags
}
