package main

/*
#include <stdint.h>
*/
import "C"

import bridge "velune.local/corebridge"

//export VeluneProbePacketStack
func VeluneProbePacketStack() C.int32_t {
	flow, err := bridge.NewPacketFlow(16)
	if err != nil {
		return 1
	}
	stack, err := bridge.NewPacketStack(flow)
	if err != nil {
		flow.Close()
		return 2
	}
	if err = stack.Start(); err != nil {
		flow.Close()
		return 3
	}
	flow.Close()
	if err = stack.Close(); err != nil {
		return 4
	}
	return 0
}

func main() {}
