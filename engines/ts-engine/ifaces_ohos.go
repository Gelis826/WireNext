//go:build android || ohos

package main

import (
	"sync"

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

func applyPlatformDefaultRouteHints(ifName, gateway string) {
	if ifName != "" {
		netmon.UpdateLastKnownDefaultRouteInterface(ifName)
	}
	if gateway != "" {
		netmon.UpdateLastKnownDefaultGateway(gateway)
	}
}

// safeGetInterfacesOHOS is 100% pure Go: zero AF_NETLINK, zero ioctl, zero
// /sys/class/net reads, and zero 133 KB Cgo NetConn_ConnectionProperties
// allocations. Physical interface metadata is passed from managed ArkTS
// (@kit.NetworkKit connection.getConnectionProperties) via SessionOptions,
// with a guaranteed loopback fallback when unavailable.
func safeGetInterfacesOHOS() ([]netmon.Interface, error) {
	ifaces, err := currentSafeInterfaces()
	if err != nil || len(ifaces) == 0 {
		return loopbackFallbackInterfaces(), nil
	}
	return ifaces, nil
}
