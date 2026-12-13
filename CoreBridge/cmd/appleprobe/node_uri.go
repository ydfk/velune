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

type nodeURIReply struct {
	SchemaVersion int                  `json:"schemaVersion"`
	Conversion    json.RawMessage      `json:"conversion,omitempty"`
	Failure       *bridge.NodeURIError `json:"failure,omitempty"`
}

//export VeluneConvertNodeURIs
func VeluneConvertNodeURIs(content *C.char, length C.int32_t, directory *C.char, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxNodeURIInputSize || directory == nil || output == nil || capacity < 1 || capacity > bridge.MaxNodeURIResultSize {
		return -1
	}
	conversion, err := bridge.ConvertNodeURIs(C.GoBytes(unsafe.Pointer(content), C.int(length)), C.GoString(directory))
	reply := nodeURIReply{SchemaVersion: 1}
	if err == nil {
		reply.Conversion = conversion
	} else {
		var failure *bridge.NodeURIError
		if !errors.As(err, &failure) {
			failure = &bridge.NodeURIError{Code: "unavailable"}
		}
		reply.Failure = failure
	}
	encoded, err := json.Marshal(reply)
	if err != nil {
		return -1
	}
	return copyResourceResult(encoded, output, capacity)
}
