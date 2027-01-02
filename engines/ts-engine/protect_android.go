//go:build android || ohos

package main

import (
	"fmt"
	"sync/atomic"

	"tailscale.com/net/netns"
)

var (
	protectErrLogCount  atomic.Int32
	protectZeroNetWarn  atomic.Bool
)

func registerPlatformProtectFunc() {
	netns.SetAndroidProtectFunc(func(fd int) error {
		nid := physicalNetID.Load()
		if nid <= 0 {
			if protectZeroNetWarn.CompareAndSwap(false, true) {
				emitLog(5, "[ts] protectSocketFD skipped because physicalNetID=0")
			}
			return nil
		}
		rc := protectSocketFD(fd)
		if rc != 0 {
			if protectErrLogCount.Add(1) <= 5 {
				emitLog(5, fmt.Sprintf("[ts] OH_NetConn_BindSocket(fd=%d, netId=%d) rc=%d", fd, nid, rc))
			}
			return fmt.Errorf("OH_NetConn_BindSocket rc=%d", rc)
		}
		return nil
	})
}
