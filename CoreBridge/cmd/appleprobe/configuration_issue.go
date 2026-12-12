package main

/*
#include <stdint.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"
	bridge "velune.local/corebridge"
)

//export VeluneExplainConfigurationFailure
func VeluneExplainConfigurationFailure(content *C.char, length C.int32_t, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || output == nil || capacity < 1 || capacity > 16*1024 {
		return -1
	}
	issue := bridge.ExplainConfigurationFailure(C.GoBytes(unsafe.Pointer(content), C.int(length)))
	encoded, err := json.Marshal(issue)
	if err != nil || len(encoded) > int(capacity) {
		return -1
	}
	copy(unsafe.Slice((*byte)(unsafe.Pointer(output)), int(capacity)), encoded)
	return C.int32_t(len(encoded))
}
