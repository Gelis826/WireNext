//go:build !android && !ohos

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
		netmon.RegisterInterfaceGetter(currentSafeInterfaces)
	})
}

func applyPlatformDefaultRouteHints(_, _ string) {}
