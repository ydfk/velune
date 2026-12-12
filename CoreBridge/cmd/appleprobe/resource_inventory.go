package main

/*
#include <stdint.h>
*/
import "C"
import (
	"unsafe"
	bridge "velune.local/corebridge"
)

//export VeluneDescribeResources
func VeluneDescribeResources(source *C.char, sourceLength C.int32_t, compiled *C.char, compiledLength C.int32_t, output *C.char, capacity C.int32_t) C.int32_t {
	if source == nil || sourceLength < 1 || sourceLength > bridge.MaxConfigurationSize || compiledLength < 0 || compiledLength > bridge.MaxConfigurationSize ||
		(compiledLength > 0 && compiled == nil) || output == nil || capacity < 1 || capacity > bridge.MaxResourceInventorySize {
		return -1
	}
	var frozen []byte
	if compiledLength > 0 {
		frozen = C.GoBytes(unsafe.Pointer(compiled), C.int(compiledLength))
	}
	encoded, err := bridge.DescribeResources(C.GoBytes(unsafe.Pointer(source), C.int(sourceLength)), frozen)
	if err != nil {
		return resourceFailure(err)
	}
	return copyResourceResult(encoded, output, capacity)
}
