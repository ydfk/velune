package main

/*
#include <stdint.h>
*/
import "C"

import (
	"unsafe"
	bridge "velune.local/corebridge"
)

//export VeluneBuildNodeCatalog
func VeluneBuildNodeCatalog(content *C.char, length C.int32_t, directory *C.char, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxConfigurationSize || directory == nil ||
		output == nil || capacity < 1 || capacity > bridge.MaxCatalogSize {
		return -1
	}
	encoded, err := bridge.BuildNodeCatalog(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory))
	if err != nil {
		return resourceFailure(err)
	}
	return copyResourceResult(encoded, output, capacity)
}
