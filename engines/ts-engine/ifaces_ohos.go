//go:build android || ohos

package main

/*
#include <errno.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <network/netmanager/net_connection.h>

static int ohos_ioctl_iface_info(const char* name, int* out_index, int* out_mtu, unsigned int* out_flags, char* out_ipv4, size_t ipv4_len) {
    if (!name || !name[0]) return -1;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -2;

    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifr_name, name, IFNAMSIZ - 1);

    if (out_index) {
        *out_index = (ioctl(fd, SIOCGIFINDEX, &ifr) == 0) ? ifr.ifr_ifindex : 0;
    }
    if (out_mtu) {
        *out_mtu = (ioctl(fd, SIOCGIFMTU, &ifr) == 0) ? ifr.ifr_mtu : 1500;
    }
    if (out_flags) {
        *out_flags = (ioctl(fd, SIOCGIFFLAGS, &ifr) == 0) ? (unsigned int)(unsigned short)ifr.ifr_flags : 0;
    }
    if (out_ipv4 && ipv4_len > 0) {
        out_ipv4[0] = '\0';
        memset(&ifr, 0, sizeof(ifr));
        strncpy(ifr.ifr_name, name, IFNAMSIZ - 1);
        if (ioctl(fd, SIOCGIFADDR, &ifr) == 0) {
            struct sockaddr_in* sin = (struct sockaddr_in*)&ifr.ifr_addr;
            if (sin->sin_family == AF_INET) {
                inet_ntop(AF_INET, &sin->sin_addr, out_ipv4, ipv4_len);
            }
        }
    }
    close(fd);
    return 0;
}

static int ohos_ioctl_ipv4_prefix(const char* name, int* out_prefix) {
    if (!name || !name[0] || !out_prefix) return -1;
    *out_prefix = 24;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -2;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifr_name, name, IFNAMSIZ - 1);
    int rc = -3;
    if (ioctl(fd, SIOCGIFNETMASK, &ifr) == 0) {
        struct sockaddr_in* sin = (struct sockaddr_in*)&ifr.ifr_netmask;
        uint32_t mask = ntohl(sin->sin_addr.s_addr);
        int bits = 0;
        for (int i = 31; i >= 0; i--) {
            if ((mask >> i) & 1U) bits++;
            else break;
        }
        *out_prefix = bits;
        rc = 0;
    }
    close(fd);
    return rc;
}

static int ohos_netconn_get_physical_prop(int32_t preferred_net_id, NetConn_ConnectionProperties* out_prop) {
    if (!out_prop) return -1;
    memset(out_prop, 0, sizeof(*out_prop));

    if (preferred_net_id > 0) {
        NetConn_NetHandle h = { .netId = preferred_net_id };
        if (OH_NetConn_GetConnectionProperties(&h, out_prop) == 0 && out_prop->ifaceName[0] != '\0') {
            return 0;
        }
    }

    NetConn_NetHandle def = { .netId = 0 };
    if (OH_NetConn_GetDefaultNet(&def) == 0 && def.netId > 0) {
        NetConn_NetCapabilities caps;
        memset(&caps, 0, sizeof(caps));
        int is_vpn_only = 0;
        if (OH_NetConn_GetNetCapabilities(&def, &caps) == 0 && caps.bearerTypesSize > 0) {
            is_vpn_only = 1;
            for (int32_t i = 0; i < caps.bearerTypesSize && i < NETCONN_MAX_BEARER_TYPE_SIZE; i++) {
                if (caps.bearerTypes[i] != NETCONN_BEARER_VPN) {
                    is_vpn_only = 0;
                    break;
                }
            }
        }
        if (!is_vpn_only && OH_NetConn_GetConnectionProperties(&def, out_prop) == 0 && out_prop->ifaceName[0] != '\0') {
            return 0;
        }
    }

    NetConn_NetHandleList list;
    memset(&list, 0, sizeof(list));
    if (OH_NetConn_GetAllNets(&list) == 0) {
        for (int32_t i = 0; i < list.netHandleListSize && i < NETCONN_MAX_NET_SIZE; i++) {
            NetConn_NetHandle h = list.netHandles[i];
            if (h.netId <= 0) continue;
            NetConn_NetCapabilities caps;
            memset(&caps, 0, sizeof(caps));
            int is_vpn_only = 0;
            if (OH_NetConn_GetNetCapabilities(&h, &caps) == 0 && caps.bearerTypesSize > 0) {
                is_vpn_only = 1;
                for (int32_t j = 0; j < caps.bearerTypesSize && j < NETCONN_MAX_BEARER_TYPE_SIZE; j++) {
                    if (caps.bearerTypes[j] != NETCONN_BEARER_VPN) {
                        is_vpn_only = 0;
                        break;
                    }
                }
            }
            if (!is_vpn_only && OH_NetConn_GetConnectionProperties(&h, out_prop) == 0 && out_prop->ifaceName[0] != '\0') {
                return 0;
            }
        }
    }
    return -1;
}
*/
import "C"

import (
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"unsafe"

	"golang.org/x/sys/unix"
	"tailscale.com/net/netmon"
)

var registerIfaceGetterOnce sync.Once

func init() {
	registerSafeInterfaceGetter()
}

func registerSafeInterfaceGetter() {
	registerIfaceGetterOnce.Do(func() {
		netmon.RegisterInterfaceGetter(safeGetInterfacesOHOS)
	})
}

func posixFlagsToNet(raw uint32) net.Flags {
	var f net.Flags
	if raw&unix.IFF_UP != 0 {
		f |= net.FlagUp
	}
	if raw&unix.IFF_BROADCAST != 0 {
		f |= net.FlagBroadcast
	}
	if raw&unix.IFF_LOOPBACK != 0 {
		f |= net.FlagLoopback
	}
	if raw&unix.IFF_POINTOPOINT != 0 {
		f |= net.FlagPointToPoint
	}
	if raw&unix.IFF_MULTICAST != 0 {
		f |= net.FlagMulticast
	}
	if raw&unix.IFF_RUNNING != 0 {
		f |= net.FlagRunning
	}
	return f
}

func queryNetConnInterfaces() ([]rawIfaceEntry, string, string) {
	prop := (*C.NetConn_ConnectionProperties)(C.calloc(1, C.sizeof_NetConn_ConnectionProperties))
	if prop == nil {
		return nil, "", ""
	}
	defer C.free(unsafe.Pointer(prop))

	pref := C.int32_t(physicalNetID.Load())
	if C.ohos_netconn_get_physical_prop(pref, prop) != 0 {
		return nil, "", ""
	}

	ifName := strings.TrimSpace(C.GoString(&prop.ifaceName[0]))
	if ifName == "" {
		return nil, "", ""
	}
	mtu := int(prop.mtu)
	if mtu < 576 {
		mtu = 1500
	}

	var addrs []string
	addrCount := int(prop.netAddrListSize)
	if addrCount > C.NETCONN_MAX_ADDR_SIZE {
		addrCount = C.NETCONN_MAX_ADDR_SIZE
	}
	for i := 0; i < addrCount; i++ {
		na := &prop.netAddrList[i]
		ipStr := strings.TrimSpace(C.GoString(&na.address[0]))
		if ipStr == "" {
			continue
		}
		prefix := int(na.prefixlen)
		if prefix <= 0 {
			if strings.Contains(ipStr, ":") {
				prefix = 64
			} else {
				prefix = 24
			}
		}
		addrs = append(addrs, fmt.Sprintf("%s/%d", ipStr, prefix))
	}

	gwStr := ""
	routeCount := int(prop.routeListSize)
	if routeCount > C.NETCONN_MAX_ROUTE_SIZE {
		routeCount = C.NETCONN_MAX_ROUTE_SIZE
	}
	for i := 0; i < routeCount; i++ {
		rt := &prop.routeList[i]
		if rt.isDefaultRoute != 0 && rt.hasGateway != 0 {
			cand := strings.TrimSpace(C.GoString(&rt.gateway.address[0]))
			if cand != "" && cand != "0.0.0.0" && cand != "::" {
				gwStr = cand
				break
			}
		}
	}

	var cIdx C.int
	var cMtu C.int
	var cFlags C.uint
	cname := C.CString(ifName)
	defer C.free(unsafe.Pointer(cname))
	_ = C.ohos_ioctl_iface_info(cname, &cIdx, &cMtu, &cFlags, nil, 0)
	idx := int(cIdx)
	if idx <= 0 {
		idx = 2
	}
	flags := net.FlagUp | net.FlagRunning | net.FlagMulticast | net.FlagBroadcast
	if cFlags != 0 {
		flags = posixFlagsToNet(uint32(cFlags)) | net.FlagUp | net.FlagRunning
	}

	entries := []rawIfaceEntry{
		{
			Name:  "lo",
			Index: 1,
			MTU:   65536,
			Flags: net.FlagUp | net.FlagLoopback | net.FlagRunning,
			Addrs: []string{"127.0.0.1/8", "::1/128"},
		},
		{
			Name:  ifName,
			Index: idx,
			MTU:   mtu,
			Flags: flags,
			Addrs: addrs,
		},
	}
	return entries, ifName, gwStr
}

func querySysfsIoctlInterfaces() []rawIfaceEntry {
	dirEntries, err := os.ReadDir("/sys/class/net")
	if err != nil {
		return nil
	}
	var out []rawIfaceEntry
	for _, de := range dirEntries {
		name := strings.TrimSpace(de.Name())
		if name == "" {
			continue
		}
		cname := C.CString(name)
		var cIdx C.int
		var cMtu C.int
		var cFlags C.uint
		var ipBuf [64]C.char
		rc := C.ohos_ioctl_iface_info(cname, &cIdx, &cMtu, &cFlags, &ipBuf[0], C.size_t(len(ipBuf)))
		var prefix C.int = 24
		_ = C.ohos_ioctl_ipv4_prefix(cname, &prefix)
		C.free(unsafe.Pointer(cname))
		if rc != 0 {
			continue
		}
		var addrs []string
		ipStr := strings.TrimSpace(C.GoString(&ipBuf[0]))
		if ipStr != "" {
			addrs = append(addrs, fmt.Sprintf("%s/%d", ipStr, int(prefix)))
		}
		if name == "lo" && len(addrs) == 0 {
			addrs = []string{"127.0.0.1/8", "::1/128"}
		}
		out = append(out, rawIfaceEntry{
			Name:  name,
			Index: int(cIdx),
			MTU:   int(cMtu),
			Flags: posixFlagsToNet(uint32(cFlags)),
			Addrs: addrs,
		})
	}
	return out
}

// safeGetInterfacesOHOS never opens AF_NETLINK / NETLINK_ROUTE and never calls
// Go stdlib net.Interfaces() or net.Interface.Addrs(), avoiding HarmonyOS NEXT
// SELinux "route ip+net: netlinkrib: permission denied".
func safeGetInterfacesOHOS() ([]netmon.Interface, error) {
	// Tier 1: HarmonyOS NDK NetConn (zero netlink, real Wi-Fi/Cellular iface + IP + gateway).
	if ncEntries, ifName, gwStr := queryNetConnInterfaces(); len(ncEntries) > 0 {
		if ifName != "" {
			netmon.UpdateLastKnownDefaultRouteInterface(ifName)
		}
		if gwStr != "" {
			netmon.UpdateLastKnownDefaultGateway(gwStr)
		}
		converted := convertRawEntriesToNetmon(ncEntries)
		if hasUsableNonLoopback(converted) {
			return converted, nil
		}
	}

	// Tier 2: /sys/class/net + AF_INET SOCK_DGRAM ioctls (zero netlink).
	if sysEntries := querySysfsIoctlInterfaces(); len(sysEntries) > 0 {
		converted := convertRawEntriesToNetmon(sysEntries)
		if hasUsableNonLoopback(converted) {
			return converted, nil
		}
	}

	// Tier 3: clean synthetic loopback fallback so startup never fails in strict sandboxes.
	return loopbackFallbackInterfaces(), nil
}
