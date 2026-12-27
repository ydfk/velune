package main

/*
#include <stdint.h>
*/
import "C"

import (
	"encoding/json"
	"errors"
	"unsafe"

	bridge "velune.local/corebridge"
)

func resourceFailure(err error) C.int32_t {
	if errors.Is(err, bridge.ErrGeodataRequired) {
		return -10
	}
	if errors.Is(err, bridge.ErrConfigurationLimit) {
		return -7
	}
	if errors.Is(err, bridge.ErrResourceUnsupported) {
		return -8
	}
	if errors.Is(err, bridge.ErrResource) {
		return -9
	}
	return -resultCode(err)
}

func copyResourceResult(content []byte, output *C.char, capacity C.int32_t) C.int32_t {
	if output == nil {
		return -7
	}
	if len(content) > int(capacity) {
		// -11 仅表示调用方提供的输出缓冲区偏小，可按需扩容后重试，区别于真正的 -7 容量超限。
		return -11
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(output)), int(capacity)), content)
	return C.int32_t(len(content))
}

//export VelunePlanResources
func VelunePlanResources(content *C.char, length C.int32_t, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || output == nil || capacity < 1 || capacity > 4*1024*1024 {
		return -1
	}
	plan, err := bridge.PlanResources(C.GoBytes(unsafe.Pointer(content), C.int(length)))
	if err != nil {
		return resourceFailure(err)
	}
	encoded, err := json.Marshal(plan)
	if err != nil {
		return -1
	}
	return copyResourceResult(encoded, output, capacity)
}

//export VeluneCompileResources
func VeluneCompileResources(content *C.char, length C.int32_t, directory *C.char, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil || capacity < 1 || capacity > bridge.MaxConfigurationSize {
		return -1
	}
	compiled, err := bridge.CompileResourceConfiguration(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory))
	if err != nil {
		return resourceFailure(err)
	}
	return copyResourceResult(compiled, output, capacity)
}

//export VeluneCompileResourcesForTarget
func VeluneCompileResourcesForTarget(
	content *C.char, length C.int32_t, directory *C.char, target *C.char,
	output *C.char, capacity C.int32_t,
	reportOutput *C.char, reportCapacity C.int32_t, reportLength *C.int32_t,
) C.int32_t {
	return VeluneCompileResourcesWithOptions(
		content, length, directory, target,
		nil, 0,
		output, capacity,
		reportOutput, reportCapacity, reportLength,
	)
}

//export VeluneCompileResourcesWithOptions
func VeluneCompileResourcesWithOptions(
	content *C.char, length C.int32_t, directory *C.char, target *C.char,
	optionsJSON *C.char, optionsLength C.int32_t,
	output *C.char, capacity C.int32_t,
	reportOutput *C.char, reportCapacity C.int32_t, reportLength *C.int32_t,
) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil || capacity < 1 || capacity > bridge.MaxConfigurationSize {
		return -1
	}
	if optionsLength < 0 || optionsLength > 64*1024 {
		return -1
	}
	targetName := bridge.TargetAppleTunnel
	if target != nil {
		targetName = C.GoString(target)
	}
	var opts []byte
	if optionsJSON != nil && optionsLength > 0 {
		opts = C.GoBytes(unsafe.Pointer(optionsJSON), C.int(optionsLength))
	}
	compiled, report, err := bridge.CompileResourceConfigurationWithOptions(
		C.GoBytes(unsafe.Pointer(content), C.int(length)),
		C.GoString(directory),
		targetName,
		opts,
	)
	if err != nil {
		return resourceFailure(err)
	}
	if reportLength != nil {
		*reportLength = 0
		if reportOutput != nil && reportCapacity >= C.int32_t(len(report)) && len(report) > 0 {
			copy(unsafe.Slice((*byte)(unsafe.Pointer(reportOutput)), int(reportCapacity)), report)
			*reportLength = C.int32_t(len(report))
		}
	}
	return copyResourceResult(compiled, output, capacity)
}

//export VelunePlanResourcesWithInputs
func VelunePlanResourcesWithInputs(content *C.char, length C.int32_t, directory *C.char, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil || output == nil || capacity < 1 || capacity > 4*1024*1024 {
		return -1
	}
	plan, err := bridge.PlanResourcesWithInputs(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory))
	if err != nil {
		return resourceFailure(err)
	}
	encoded, err := json.Marshal(plan)
	if err != nil {
		return -1
	}
	return copyResourceResult(encoded, output, capacity)
}

//export VeluneLastResourceDiagnostic
func VeluneLastResourceDiagnostic(output *C.char, capacity C.int32_t) C.int32_t {
	if output == nil || capacity < 1 || capacity > 16*1024 {
		return -1
	}
	encoded := bridge.LastResourceDiagnosticJSON()
	if len(encoded) == 0 {
		return 0
	}
	if len(encoded) > int(capacity) {
		return -11
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(output)), int(capacity)), encoded)
	return C.int32_t(len(encoded))
}
