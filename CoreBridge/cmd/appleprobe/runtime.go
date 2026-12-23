package main

/*
#include <stdint.h>
typedef void (*VeluneStartupCallback)(void *, int32_t);
static inline void notifyStartup(VeluneStartupCallback callback, void *context, int32_t stage) {
    if (callback) callback(context, stage);
}
*/
import "C"

import (
	"context"
	"errors"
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
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil {
		return 1
	}
	*output = 0
	iface := ""
	if outbound != nil {
		iface = C.GoString(outbound)
	}
	// 只约束 iOS 隧道进程的 Go 堆，设为 28 MiB 以在避免大订阅 GC 抖动与预留 Swift/mmap 空间之间取得平衡。
	if runtime.GOOS == "ios" && iface != "" {
		debug.SetMemoryLimit(28 << 20)
		debug.SetGCPercent(25)
	}
	started, err := bridge.StartWithProgress(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory), iface, func(stage int) {
		C.notifyStartup(callback, user, C.int32_t(stage))
	})
	if err != nil {
		return resultCode(err)
	}
	if runtime.GOOS == "ios" && iface != "" {
		bridge.TrimMemory(false)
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

//export VeluneRuntimeDNSReady
func VeluneRuntimeDNSReady(handle C.uint64_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime != nil && runtime.DNSReady() {
		return 1
	}
	return 0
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
