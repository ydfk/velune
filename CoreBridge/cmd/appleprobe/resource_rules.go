package main

/*
#include <stdint.h>
*/
import "C"

import (
	"bytes"
	"encoding/json"
	"io"
	"unsafe"

	bridge "velune.local/corebridge"
)

//export VeluneReadResourceRules
func VeluneReadResourceRules(compiled *C.char, length C.int32_t, request *C.char, requestLength C.int32_t, output *C.char, capacity C.int32_t) C.int32_t {
	if compiled == nil || length < 1 || length > bridge.MaxConfigurationSize || request == nil || requestLength < 1 || requestLength > 2048 || output == nil || capacity < 1 || capacity > bridge.MaxResourceRuleReply {
		return -1
	}
	decoder := json.NewDecoder(bytes.NewReader(C.GoBytes(unsafe.Pointer(request), C.int(requestLength))))
	decoder.DisallowUnknownFields()
	var query bridge.ResourceRuleQuery
	if decoder.Decode(&query) != nil {
		return -1
	}
	var extra any
	if decoder.Decode(&extra) != io.EOF {
		return -1
	}
	encoded, err := bridge.ReadResourceRules(C.GoBytes(unsafe.Pointer(compiled), C.int(length)), query)
	if err != nil {
		return resourceFailure(err)
	}
	return copyResourceResult(encoded, output, capacity)
}
