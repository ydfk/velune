package main

/*
#include <stdint.h>
#include <stdlib.h>
typedef void (*VeluneStartupCallback)(void *, int32_t);
typedef void (*VeluneTraceCallback)(void *, const char *);
static inline void notifyStartup(VeluneStartupCallback callback, void *context, int32_t stage) {
    if (callback) callback(context, stage);
}
static inline void notifyTrace(VeluneTraceCallback callback, void *context, const char *message) {
    if (callback && message) callback(context, message);
}
*/
import "C"

import (
	"context"
	"errors"
	"fmt"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
	"time"
	"unsafe"

	bridge "velune.local/corebridge"
)

var handles = struct {
	sync.Mutex
	next   uint64
	values map[uint64]*bridge.Runtime
}{values: make(map[uint64]*bridge.Runtime)}

func runtimeFor(handle C.uint64_t) *bridge.Runtime {
	handles.Lock()
	defer handles.Unlock()
	return handles.values[uint64(handle)]
}

func resultCode(err error) C.int32_t {
	switch {
	case err == nil:
		return 0
	case errors.Is(err, bridge.ErrAlreadyRunning):
		return 3
	case errors.Is(err, bridge.ErrQueueFull):
		return 4
	case errors.Is(err, context.DeadlineExceeded):
		return 5
	case errors.Is(err, os.ErrClosed):
		return 6
	case errors.Is(err, bridge.ErrPortInUse):
		return 9
	case errors.Is(err, bridge.ErrPermissionDenied):
		return 10
	case errors.Is(err, bridge.ErrNativeTunFailed):
		return 11
	case errors.Is(err, bridge.ErrNativeTunUnsupported):
		return 12
	default:
		return 1
	}
}

//export VeluneRuntimeStart
func VeluneRuntimeStart(content *C.char, length C.int32_t, directory *C.char, outbound *C.char, output *C.uint64_t) C.int32_t {
	return VeluneRuntimeStartObserved(content, length, directory, outbound, output, nil, nil)
}

//export VeluneRuntimeStartObserved
func VeluneRuntimeStartObserved(content *C.char, length C.int32_t, directory *C.char, outbound *C.char, output *C.uint64_t, callback C.VeluneStartupCallback, user unsafe.Pointer) C.int32_t {
	return VeluneRuntimeStartTraced(content, length, directory, outbound, output, callback, nil, user)
}

//export VeluneRuntimeStartTraced
func VeluneRuntimeStartTraced(content *C.char, length C.int32_t, directory *C.char, outbound *C.char, output *C.uint64_t, callback C.VeluneStartupCallback, traceCallback C.VeluneTraceCallback, user unsafe.Pointer) (status C.int32_t) {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil {
		return 1
	}
	*output = 0
	iface := ""
	if outbound != nil {
		iface = C.GoString(outbound)
	}
	emit := func(msg string) {
		if traceCallback == nil {
			return
		}
		cmsg := C.CString(msg)
		C.notifyTrace(traceCallback, user, cmsg)
		C.free(unsafe.Pointer(cmsg))
	}
	defer func() {
		if recovered := recover(); recovered != nil {
			// 只输出 panic 类型与运行时错误类别，避免泄露订阅或地址信息。
			if _, isRuntimeErr := recovered.(runtime.Error); isRuntimeErr {
				emit(fmt.Sprintf("go_panic runtimeErr=%v", recovered))
			} else {
				emit(fmt.Sprintf("go_panic type=%T", recovered))
			}
			status = 1
		}
	}()
	// iOS 隧道采用两段式 Go 堆软目标：解析期放宽至 26 MiB / GCPercent 40 避免大订阅 GC 抖动，
	// 初始化回收完成后收紧至稳态 22 MiB / GCPercent 30，为常驻已编译 Matcher 与活跃连接留出余量。
	if runtime.GOOS == "ios" && iface != "" {
		runtime.GOMAXPROCS(2)
		debug.SetMemoryLimit(26 << 20)
		debug.SetGCPercent(40)
	}
	started, err := bridge.StartWithTrace(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory), iface, func(stage int) {
		C.notifyStartup(callback, user, C.int32_t(stage))
	}, emit)
	if err != nil {
		emit(fmt.Sprintf("start_error code=%d", resultCode(err)))
		return resultCode(err)
	}
	if runtime.GOOS == "ios" && iface != "" {
		bridge.TrimMemory(false)
		debug.SetMemoryLimit(22 << 20)
		debug.SetGCPercent(30)
	}
	return registerRuntime(started, output)
}

//export VeluneLocalProxyStart
func VeluneLocalProxyStart(content *C.char, length C.int32_t, directory *C.char, output *C.uint64_t, port *C.int32_t) C.int32_t {
	return VeluneLocalProxyStartWithOptions(content, length, directory, 0, 0, output, port)
}

//export VeluneLocalProxyStartWithOptions
func VeluneLocalProxyStartWithOptions(content *C.char, length C.int32_t, directory *C.char, requestedPort C.int32_t, allowLAN C.int32_t, output *C.uint64_t, port *C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil || port == nil {
		return 1
	}
	if requestedPort < 0 || requestedPort > 65535 {
		return 1
	}
	*output = 0
	*port = 0
	current, number, err := bridge.StartLocalProxyWithOptions(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory), int(requestedPort), allowLAN != 0)
	if err != nil {
		return resultCode(err)
	}
	*port = C.int32_t(number)
	return registerRuntime(current, output)
}

//export VeluneNativeTunStart
func VeluneNativeTunStart(
	content *C.char,
	length C.int32_t,
	directory *C.char,
	optionsJSON *C.char,
	optionsLength C.int32_t,
	output *C.uint64_t,
	deviceOut *C.char,
	deviceCapacity C.int32_t,
	boundPortOut *C.int32_t,
	errorOut *C.char,
	errorCapacity C.int32_t,
) (status C.int32_t) {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil {
		return 1
	}
	*output = 0
	if boundPortOut != nil {
		*boundPortOut = 0
	}
	if deviceOut != nil && deviceCapacity > 0 {
		*deviceOut = 0
	}
	if errorOut != nil && errorCapacity > 0 {
		*errorOut = 0
	}
	writeCStr := func(dst *C.char, capacity C.int32_t, text string) {
		if dst == nil || capacity < 2 || text == "" {
			return
		}
		limit := int(capacity) - 1
		if len(text) > limit {
			text = text[:limit]
		}
		buf := unsafe.Slice((*byte)(unsafe.Pointer(dst)), int(capacity))
		n := copy(buf, text)
		buf[n] = 0
	}
	defer func() {
		if recovered := recover(); recovered != nil {
			writeCStr(errorOut, errorCapacity, fmt.Sprintf("panic:%T", recovered))
			status = 11
		}
	}()
	var rawOpts []byte
	if optionsJSON != nil && optionsLength > 0 && optionsLength <= 16384 {
		rawOpts = C.GoBytes(unsafe.Pointer(optionsJSON), C.int(optionsLength))
	}
	opts, err := bridge.ParseNativeTunOptionsForBridge(rawOpts)
	if err != nil {
		writeCStr(errorOut, errorCapacity, err.Error())
		return resultCode(err)
	}
	current, deviceName, boundPort, err := bridge.StartNativeTun(
		C.GoBytes(unsafe.Pointer(content), C.int(length)),
		C.GoString(directory),
		opts,
	)
	if err != nil {
		writeCStr(errorOut, errorCapacity, err.Error())
		return resultCode(err)
	}
	writeCStr(deviceOut, deviceCapacity, deviceName)
	if boundPortOut != nil {
		*boundPortOut = C.int32_t(boundPort)
	}
	return registerRuntime(current, output)
}

//export VeluneNativeTunSetEnabled
func VeluneNativeTunSetEnabled(
	handle C.uint64_t,
	enabled C.int32_t,
	optionsJSON *C.char,
	optionsLength C.int32_t,
	deviceOut *C.char,
	deviceCapacity C.int32_t,
	boundPortOut *C.int32_t,
	errorOut *C.char,
	errorCapacity C.int32_t,
) (status C.int32_t) {
	if boundPortOut != nil {
		*boundPortOut = 0
	}
	if deviceOut != nil && deviceCapacity > 0 {
		*deviceOut = 0
	}
	if errorOut != nil && errorCapacity > 0 {
		*errorOut = 0
	}
	writeCStr := func(dst *C.char, capacity C.int32_t, text string) {
		if dst == nil || capacity < 2 || text == "" {
			return
		}
		limit := int(capacity) - 1
		if len(text) > limit {
			text = text[:limit]
		}
		buf := unsafe.Slice((*byte)(unsafe.Pointer(dst)), int(capacity))
		n := copy(buf, text)
		buf[n] = 0
	}
	defer func() {
		if recovered := recover(); recovered != nil {
			writeCStr(errorOut, errorCapacity, fmt.Sprintf("panic:%T", recovered))
			status = 11
		}
	}()
	rt := runtimeFor(handle)
	if rt == nil {
		writeCStr(errorOut, errorCapacity, bridge.ErrNotRunning.Error())
		return 2
	}
	var rawOpts []byte
	if optionsJSON != nil && optionsLength > 0 && optionsLength <= 16384 {
		rawOpts = C.GoBytes(unsafe.Pointer(optionsJSON), C.int(optionsLength))
	}
	opts, err := bridge.ParseNativeTunOptionsForBridge(rawOpts)
	if err != nil {
		writeCStr(errorOut, errorCapacity, err.Error())
		return resultCode(err)
	}
	deviceName, boundPort, err := rt.SetNativeTunEnabled(enabled != 0, opts)
	if err != nil {
		writeCStr(errorOut, errorCapacity, err.Error())
		return resultCode(err)
	}
	writeCStr(deviceOut, deviceCapacity, deviceName)
	if boundPortOut != nil {
		*boundPortOut = C.int32_t(boundPort)
	}
	return 0
}

func registerRuntime(runtime *bridge.Runtime, output *C.uint64_t) C.int32_t {
	handles.Lock()
	handles.next++
	identifier := handles.next
	handles.values[identifier] = runtime
	handles.Unlock()
	*output = C.uint64_t(identifier)
	return 0
}

//export VeluneRuntimeStop
func VeluneRuntimeStop(handle C.uint64_t) C.int32_t {
	handles.Lock()
	runtime := handles.values[uint64(handle)]
	delete(handles.values, uint64(handle))
	handles.Unlock()
	if runtime == nil {
		return 0
	}
	return resultCode(runtime.Stop())
}

//export VeluneRuntimePush
func VeluneRuntimePush(handle C.uint64_t, packet *C.char, length C.int32_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime == nil {
		return 2
	}
	if packet == nil || length < 1 || length > bridge.MaxPacketSize {
		return 1
	}
	return resultCode(runtime.PushPacket(unsafe.Slice((*byte)(unsafe.Pointer(packet)), int(length))))
}

//export VeluneRuntimePull
func VeluneRuntimePull(handle C.uint64_t, buffer *C.char, capacity C.int32_t, timeoutMilliseconds C.int32_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime == nil {
		return -2
	}
	if buffer == nil || capacity < bridge.MaxPacketSize || timeoutMilliseconds < 1 || timeoutMilliseconds > 1000 {
		return -1
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMilliseconds)*time.Millisecond)
	defer cancel()
	packet, err := runtime.PullPacket(ctx)
	if err != nil {
		return -resultCode(err)
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(buffer)), int(capacity)), packet)
	return C.int32_t(len(packet))
}

//export VeluneRuntimePullBatch
func VeluneRuntimePullBatch(handle C.uint64_t, buffer *C.char, capacity C.int32_t, lengths *C.int32_t, maxPackets C.int32_t, timeoutMilliseconds C.int32_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime == nil {
		return -2
	}
	if buffer == nil || lengths == nil || maxPackets < 1 || maxPackets > 64 || capacity < bridge.MaxPacketSize || timeoutMilliseconds < 1 || timeoutMilliseconds > 1000 {
		return -1
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMilliseconds)*time.Millisecond)
	defer cancel()
	dst := unsafe.Slice((*byte)(unsafe.Pointer(buffer)), int(capacity))
	lens := unsafe.Slice((*int32)(unsafe.Pointer(lengths)), int(maxPackets))
	count, err := runtime.PullPacketBatch(ctx, dst, lens, int(maxPackets))
	if err != nil {
		return -resultCode(err)
	}
	return C.int32_t(count)
}

//export VeluneRuntimeMemoryStats
func VeluneRuntimeMemoryStats(handle C.uint64_t, heapAlloc *C.uint64_t, heapInuse *C.uint64_t, heapUnreleased *C.uint64_t, goroutines *C.int32_t, activeConnections *C.int32_t) C.int32_t {
	rt := runtimeFor(handle)
	if rt == nil {
		return 2
	}
	stats := bridge.ReadRuntimeMemoryStats(rt)
	if heapAlloc != nil {
		*heapAlloc = C.uint64_t(stats.HeapAlloc)
	}
	if heapInuse != nil {
		*heapInuse = C.uint64_t(stats.HeapInuse)
	}
	if heapUnreleased != nil {
		*heapUnreleased = C.uint64_t(stats.HeapUnreleased)
	}
	if goroutines != nil {
		*goroutines = C.int32_t(stats.Goroutines)
	}
	if activeConnections != nil {
		*activeConnections = C.int32_t(stats.ActiveConnections)
	}
	return 0
}

//export VeluneRuntimeDNSReady
func VeluneRuntimeDNSReady(handle C.uint64_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime != nil && runtime.DNSReady() {
		return 1
	}
	return 0
}

//export VeluneRuntimeIPv6Enabled
func VeluneRuntimeIPv6Enabled(handle C.uint64_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime != nil && runtime.IPv6Enabled() {
		return 1
	}
	return 0
}

//export VeluneRuntimeNetworkDiag
func VeluneRuntimeNetworkDiag(handle C.uint64_t, buffer *C.char, capacity C.int32_t) C.int32_t {
	rt := runtimeFor(handle)
	if rt == nil || buffer == nil || capacity < 2 {
		return 0
	}
	summary := rt.NetworkDiagnosticSummary()
	if summary == "" {
		return 0
	}
	maxCopy := int(capacity) - 1
	if len(summary) > maxCopy {
		summary = summary[:maxCopy]
	}
	dst := unsafe.Slice((*byte)(unsafe.Pointer(buffer)), int(capacity))
	n := copy(dst, summary)
	dst[n] = 0
	return C.int32_t(n)
}

//export VeluneRuntimeGoroutineSummary
func VeluneRuntimeGoroutineSummary(handle C.uint64_t, buffer *C.char, capacity C.int32_t) C.int32_t {
	rt := runtimeFor(handle)
	if rt == nil || buffer == nil || capacity < 2 {
		return 0
	}
	summary := bridge.GoroutineSpikeSummary()
	if summary == "" {
		return 0
	}
	maxCopy := int(capacity) - 1
	if len(summary) > maxCopy {
		summary = summary[:maxCopy]
	}
	dst := unsafe.Slice((*byte)(unsafe.Pointer(buffer)), int(capacity))
	n := copy(dst, summary)
	dst[n] = 0
	return C.int32_t(n)
}

//export VeluneTrimMemory
func VeluneTrimMemory(aggressive C.int32_t) {
	bridge.TrimMemory(aggressive != 0)
}

//export VeluneReleaseIdleMemory
func VeluneReleaseIdleMemory() {
	bridge.ReleaseIdleMemory()
}

//export VeluneRuntimeSetInterface
func VeluneRuntimeSetInterface(handle C.uint64_t, outbound *C.char) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime == nil {
		return 2
	}
	if outbound == nil {
		return 1
	}
	runtime.UpdateOutboundInterface(C.GoString(outbound))
	return 0
}

//export VeluneRuntimeSetSuspended
func VeluneRuntimeSetSuspended(handle C.uint64_t, suspended C.int32_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime == nil {
		return 2
	}
	runtime.SetSuspended(suspended != 0)
	return 0
}

//export VeluneValidateConfiguration
func VeluneValidateConfiguration(content *C.char, length C.int32_t, directory *C.char) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil {
		return 1
	}
	_, err := bridge.ValidateConfiguration(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory))
	if errors.Is(err, bridge.ErrProviderPrototype) {
		return 8
	}
	return resultCode(err)
}
