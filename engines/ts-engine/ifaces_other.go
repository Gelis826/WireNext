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
		netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) {
			return loopbackFallbackInterfaces(), nil
		})
	})
}
