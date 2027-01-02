//go:build android || ohos

package main

import (
	"fmt"

	"tailscale.com/net/netns"
)

func registerPlatformProtectFunc() {
	netns.SetAndroidProtectFunc(func(fd int) error {
		rc := protectSocketFD(fd)
		if rc != 0 {
			return fmt.Errorf("OH_NetConn_BindSocket rc=%d", rc)
		}
		return nil
	})
}
