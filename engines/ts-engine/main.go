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

func emitLog(level int32, msg string) {
	logCbMu.RLock()
	cb := logCb
	logCbMu.RUnlock()
	if cb == nil {
		return
	}
	cmsg := C.CString(SanitizeError(msg))
	defer C.free(unsafe.Pointer(cmsg))
	C.ts_call_log_cb(cb, C.int32_t(level), cmsg)
}

func protectSocketFD(fd int) int32 {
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
	logCbMu.Lock()
	logCb = cb
	logCbMu.Unlock()
}

//export ts_engine_version
func ts_engine_version() *C.char {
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
	runtime.GC()
	debug.FreeOSMemory()
}

//export ts_parse_profile
func ts_parse_profile(raw *C.char) *C.char {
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
func ts_prepare_session(secretText *C.char, optionsJSON *C.char) *C.char {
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
	sess, err := newTSSession(h, cfg, opts)
	if err != nil {
		return cJSON(map[string]any{"ok": false, "handle": 0, "udpFds": []int{}, "mode": "dynamic_tun", "error": SanitizeError(err.Error())})
	}
	sessionsMu.Lock()
	sessions[h] = sess
	sessionsMu.Unlock()
	return cJSON(map[string]any{"ok": true, "handle": h, "udpFds": []int{}, "mode": "dynamic_tun", "error": ""})
}

//export ts_set_event_cb
func ts_set_event_cb(handle C.uint64_t, cb C.ts_event_cb_t) C.int32_t {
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
		cev := C.CString(eventType)
		cp := C.CString(payload)
		defer C.free(unsafe.Pointer(cev))
		defer C.free(unsafe.Pointer(cp))
		C.ts_call_event_cb(localCb, C.uint64_t(h), cev, cp)
	})
	return 0
}

//export ts_start_session
func ts_start_session(handle C.uint64_t) *C.char {
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return C.CString(`{"ok":false,"error":"会话不存在"}`)
	}
	if err := sess.start(); err != nil {
		return cJSON(map[string]any{"ok": false, "error": SanitizeError(err.Error())})
	}
	return C.CString(`{"ok":true,"error":""}`)
}

//export ts_provide_tun_fd
func ts_provide_tun_fd(handle C.uint64_t, tunFD C.int32_t) C.int32_t {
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
func ts_reconnect_session(handle C.uint64_t) C.int32_t {
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return -1
	}
	return C.int32_t(sess.reconnect())
}

//export ts_get_stats
func ts_get_stats(handle C.uint64_t) *C.char {
	sessionsMu.Lock()
	sess, ok := sessions[uint64(handle)]
	sessionsMu.Unlock()
	if !ok {
		return C.CString(`{"ok":false,"state":0,"errorMessage":"会话不存在"}`)
	}
	return cJSON(sess.getStats())
}

//export ts_stop_session
func ts_stop_session(handle C.uint64_t) C.int32_t {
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
