package main

/*
#include <stdint.h>
*/
import "C"

import (
	"context"
	"errors"
	"os"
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
	default:
		return 1
	}
}

//export VeluneRuntimeStart
func VeluneRuntimeStart(content *C.char, length C.int32_t, directory *C.char, outbound *C.char, output *C.uint64_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil {
		return 1
	}
	*output = 0
	iface := ""
	if outbound != nil {
		iface = C.GoString(outbound)
	}
	runtime, err := bridge.StartRuntime(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory), iface)
	if err != nil {
		return resultCode(err)
	}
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

//export VeluneRuntimeDNSReady
func VeluneRuntimeDNSReady(handle C.uint64_t) C.int32_t {
	runtime := runtimeFor(handle)
	if runtime != nil && runtime.DNSReady() {
		return 1
	}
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
