//go:build !android && !ohos

package main

import "sync/atomic"

// Pure-Go host test stubs so `go test ./...` passes on Linux/macOS/Windows
// without OHOS NDK or `-lnet_connection`.
var physicalNetID atomic.Int32

func emitLog(_ int32, _ string) {}

func protectSocketFD(_ int) int32 { return 0 }
