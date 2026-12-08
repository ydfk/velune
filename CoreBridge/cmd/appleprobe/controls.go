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

//export VeluneRuntimeCommand
func VeluneRuntimeCommand(handle C.uint64_t, content *C.char, length C.int32_t, output *C.char, capacity C.int32_t) C.int32_t {
	if content == nil || length < 1 || length > bridge.MaxControlSize || output == nil || capacity < 1 || capacity > bridge.MaxControlSize {
		return -1
	}
	runtime := runtimeFor(handle)
	reply := bridge.ControlReply{Error: "notRunning"}
	if runtime != nil {
		var request bridge.ControlRequest
		decoder := json.NewDecoder(bytes.NewReader(C.GoBytes(unsafe.Pointer(content), C.int(length))))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&request) != nil {
			reply.Error = "invalidRequest"
		} else if decoder.Decode(new(any)) != io.EOF {
			reply.Error = "invalidRequest"
		} else {
			reply = runtime.Command(request)
		}
	}
	encoded, err := json.Marshal(reply)
	if err != nil || len(encoded) > bridge.MaxControlSize {
		encoded = []byte("{\"error\":\"tooLarge\"}")
	}
	return copyResourceResult(encoded, output, capacity)
}
