//go:build android || ohos

package main

/*
#cgo LDFLAGS: -lnet_connection
#include <stdint.h>
#include <stdlib.h>

typedef struct {
    int32_t net_id;
} NetConn_NetHandle;

extern int32_t OH_NetConn_BindSocket(int32_t socketFd, NetConn_NetHandle* netHandle);

static inline int32_t ohos_ts_bind_socket(int32_t fd, int32_t net_id) {
    NetConn_NetHandle h;
    h.net_id = net_id;
    return OH_NetConn_BindSocket(fd, &h);
}

typedef void (*ts_log_cb_t)(int32_t level, const char* msg);
typedef void (*ts_event_cb_t)(uint64_t handle, const char* event_type, const char* payload_json);

static void ts_call_log_cb(ts_log_cb_t cb, int32_t level, const char* msg) {
    if (cb) cb(level, msg);
}
static void ts_call_event_cb(ts_event_cb_t cb, uint64_t handle, const char* ev, const char* payload) {
    if (cb) cb(handle, ev, payload);
}
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"unsafe"

	"tailscale.com/version"
)

var (
	logCbMu       sync.RWMutex
	logCb         C.ts_log_cb_t
	sessionsMu    sync.Mutex
	nextHandle    atomic.Uint64
	sessions      = map[uint64]*tsSession{}
	physicalNetID atomic.Int32
)

func formatPanic(where string, r any) string {
	return SanitizeError(fmt.Sprintf("%s panic: %v", where, r))
}

func emitLog(level int32, msg string) {
	defer func() { _ = recover() }()
	logCbMu.RLock()
	cb := logCb
	logCbMu.RUnlock()
	if cb == nil {
		return
	}
	safe := SanitizeError(msg)
	if len(safe) > 1024 {
		safe = safe[:1024]
	}
	cmsg := C.CString(safe)
	if cmsg == nil {
		return
	}
	defer C.free(unsafe.Pointer(cmsg))
	C.ts_call_log_cb(cb, C.int32_t(level), cmsg)
}

func protectSocketFD(fd int) int32 {
	if fd < 0 {
		return 0
	}
	nid := physicalNetID.Load()
	if nid <= 0 {
		return 0
	}
	return int32(C.ohos_ts_bind_socket(C.int32_t(fd), C.int32_t(nid)))
}

func cJSON(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		return C.CString(`{"ok":false,"error":"json marshal failed"}`)
	}
	return C.CString(string(b))
}

//export ts_set_log_cb
func ts_set_log_cb(cb C.ts_log_cb_t) {
	defer func() { _ = recover() }()
	logCbMu.Lock()
	logCb = cb
	logCbMu.Unlock()
}

//export ts_engine_version
func ts_engine_version() (ret *C.char) {
	defer func() {
		if r := recover(); r != nil {
			ret = C.CString("ts-engine/0.1.0 (recover)")
		}
	}()
	return C.CString("ts-engine/0.1.0 (tailscale " + version.Long() + " " + runtime.GOARCH + ")")
}

//export ts_free_string
func ts_free_string(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

//export ts_set_physical_net_id
func ts_set_physical_net_id(netID C.int32_t) {
	physicalNetID.Store(int32(netID))
}

//export ts_trim_memory
func ts_trim_memory() {
	defer func() { _ = recover() }()
	runtime.GC()
	debug.FreeOSMemory()
}

//export ts_parse_profile
func ts_parse_profile(raw *C.char) (ret *C.char) {
	defer func() {
		if r := recover(); r != nil {
			msg := formatPanic("ts_parse_profile", r)
			emitLog(6, msg)
			ret = cJSON(map[string]any{"ok": false, "protocol": "tailscale", "error": msg})
		}
	}()
	if raw == nil {
		return C.CString(`{"ok":false,"error":"配置为空"}`)
	}
	_, summary, err := ParseProfile(C.GoString(raw))
	if err != nil {
		return cJSON(map[string]any{"ok": false, "protocol": "tailscale", "error": SanitizeError(err.Error())})
	}
	return cJSON(map[string]any{"ok": true, "protocol": "tailscale", "summary": summary, "error": ""})
}

//export ts_prepare_session
func ts_prepare_session(secretText *C.char, optionsJSON *C.char) (ret *C.char) {
	defer func() {
		if r := recover(); r != nil {
			msg := formatPanic("ts_prepare_session", r)
			emitLog(6, msg)
			ret = cJSON(map[string]any{"ok": false, "handle": 0, "udpFds": []int{}, "mode": "dynamic_tun", "error": msg})
		}
	}()
	if secretText == nil {
		return C.CString(`{"ok":false,"handle":0,"udpFds":[],"mode":"dynamic_tun","error":"缺少配置"}`)
	}
	cfg, _, err := ParseProfile(C.GoString(secretText))
	if err != nil {
		return cJSON(map[string]any{"ok": false, "handle": 0, "udpFds": []int{}, "mode": "dynamic_tun", "error": SanitizeError(err.Error())})
	}
	var opts SessionOptions
	if optionsJSON != nil {
		_ = json.Unmarshal([]byte(C.GoString(optionsJSON)), &opts)
	}
	h := nextHandle.Add(1)
	emitLog(4, fmt.Sprintf("[ts] prepare handle=%d netId=%d hasIfaceHint=%v", h, opts.PhysicalNetID, opts.PhysicalIface != nil && opts.PhysicalIface.Name != ""))
	sess, err := newTSSession(h, cfg, opts)
	if err != nil {
		emitLog(6, SanitizeError("[ts] prepare failed: "+err.Error()))
		return cJSON(map[string]any{"ok": false, "handle": 0, "udpFds": []int{}, "mode": "dynamic_tun", "error": SanitizeError(err.Error())})
	}
	sessionsMu.Lock()
	sessions[h] = sess
	sessionsMu.Unlock()
	emitLog(4, fmt.Sprintf("[ts] prepare ok handle=%d", h))
	return cJSON(map[string]any{"ok": true, "handle": h, "udpFds": []int{}, "mode": "dynamic_tun", "error": ""})
}

//export ts_set_event_cb
func ts_set_event_cb(handle C.uint64_t, cb C.ts_event_cb_t) (ret C.int32_t) {
	defer func() {
		if r := recover(); r != nil {
			emitLog(6, formatPanic("ts_set_event_cb", r))
			ret = -99
		}
	}()
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return -1
	}
	if cb == nil {
		sess.setEventCb(nil)
		return 0
	}
	localCb := cb
	sess.setEventCb(func(h uint64, eventType, payload string) {
		defer func() { _ = recover() }()
		cev := C.CString(eventType)
		cp := C.CString(payload)
		if cev != nil {
			defer C.free(unsafe.Pointer(cev))
		}
		if cp != nil {
			defer C.free(unsafe.Pointer(cp))
		}
		if cev == nil || cp == nil {
			return
		}
		C.ts_call_event_cb(localCb, C.uint64_t(h), cev, cp)
	})
	return 0
}

//export ts_start_session
func ts_start_session(handle C.uint64_t) (ret *C.char) {
	defer func() {
		if r := recover(); r != nil {
			msg := formatPanic("ts_start_session", r)
			emitLog(6, msg)
			ret = cJSON(map[string]any{"ok": false, "error": msg})
		}
	}()
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return C.CString(`{"ok":false,"error":"会话不存在"}`)
	}
	emitLog(4, fmt.Sprintf("[ts] start handle=%d", uint64(handle)))
	if err := sess.start(); err != nil {
		emitLog(6, SanitizeError("[ts] start failed: "+err.Error()))
		return cJSON(map[string]any{"ok": false, "error": SanitizeError(err.Error())})
	}
	emitLog(4, fmt.Sprintf("[ts] start ok handle=%d", uint64(handle)))
	return C.CString(`{"ok":true,"error":""}`)
}

//export ts_provide_tun_fd
func ts_provide_tun_fd(handle C.uint64_t, tunFD C.int32_t) (ret C.int32_t) {
	defer func() {
		if r := recover(); r != nil {
			emitLog(6, formatPanic("ts_provide_tun_fd", r))
			ret = -99
		}
	}()
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return -1
	}
	return C.int32_t(sess.provideTunFd(int(tunFD)))
}

//export ts_submit_auth_response
func ts_submit_auth_response(handle C.uint64_t, responseJSON *C.char) C.int32_t {
	_ = responseJSON
	sessionsMu.Lock()
	_, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return -1
	}
	return 0
}

//export ts_confirm_server_cert
func ts_confirm_server_cert(handle C.uint64_t, sha256 *C.char, trust C.int32_t) C.int32_t {
	_ = handle
	_ = sha256
	_ = trust
	return 0
}

//export ts_reconnect_session
func ts_reconnect_session(handle C.uint64_t) (ret C.int32_t) {
	defer func() {
		if r := recover(); r != nil {
			emitLog(6, formatPanic("ts_reconnect_session", r))
			ret = -99
		}
	}()
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return -1
	}
	return C.int32_t(sess.reconnect())
}

//export ts_get_stats
func ts_get_stats(handle C.uint64_t) (ret *C.char) {
	defer func() {
		if r := recover(); r != nil {
			msg := formatPanic("ts_get_stats", r)
			emitLog(6, msg)
			ret = cJSON(map[string]any{"ok": false, "state": StateFailed, "errorMessage": msg})
		}
	}()
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return C.CString(`{"ok":false,"state":0,"errorMessage":"会话不存在"}`)
	}
	return cJSON(sess.getStats())
}

//export ts_stop_session
func ts_stop_session(handle C.uint64_t) (ret C.int32_t) {
	defer func() {
		if r := recover(); r != nil {
			emitLog(6, formatPanic("ts_stop_session", r))
			ret = -99
		}
	}()
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	if ok {
		delete(sessions, uint64(handle))
	}
	sessionsMu.Unlock()
	if !ok {
		return -1
	}
	sess.stop()
	return 0
}

func main() {}
