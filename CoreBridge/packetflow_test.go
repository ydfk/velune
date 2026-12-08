package corebridge

import (
	"errors"
	"os"
	"testing"
	"time"
)

func testPacket() []byte { p := make([]byte, 20); p[0] = 0x45; p[3] = 20; return p }

func TestPacketOwnershipAndBackpressure(t *testing.T) {
	f, _ := NewPacketFlow(1)
	defer f.Close()
	packet := testPacket()
	if err := f.PushInput(packet); err != nil {
		t.Fatal(err)
	}
	packet[1] = 99
	if err := f.PushInput(packet); !errors.Is(err, ErrQueueFull) {
		t.Fatal(err)
	}
	output := make([]byte, MaxPacketSize)
	n, err := f.Read(output)
	if err != nil || n != 20 || output[1] != 0 {
		t.Fatal("packet memory was not isolated")
	}
	if _, err = f.Write(output[:n]); err != nil {
		t.Fatal(err)
	}
	returned, err := f.PullOutput()
	if err != nil || len(returned) != n {
		t.Fatal("output packet lost")
	}
}

func TestCloseUnblocksConsumers(t *testing.T) {
	f, _ := NewPacketFlow(1)
	result := make(chan error, 2)
	go func() { _, err := f.Read(make([]byte, MaxPacketSize)); result <- err }()
	go func() { _, err := f.PullOutput(); result <- err }()
	f.Close()
	f.Close()
	for range 2 {
		select {
		case err := <-result:
			if !errors.Is(err, os.ErrClosed) {
				t.Fatal(err)
			}
		case <-time.After(time.Second):
			t.Fatal("close left a blocked reader")
		}
	}
	if err := f.PushInput(testPacket()); !errors.Is(err, os.ErrClosed) {
		t.Fatal(err)
	}
}

func TestPacketValidation(t *testing.T) {
	f, _ := NewPacketFlow(1)
	defer f.Close()
	for _, packet := range [][]byte{nil, {0x45}, make([]byte, 40), make([]byte, MaxPacketSize+1)} {
		if err := f.PushInput(packet); !errors.Is(err, ErrInvalidPacket) {
			t.Fatal("invalid packet accepted")
		}
	}
	if _, err := NewPacketFlow(0); err == nil {
		t.Fatal("unbounded capacity accepted")
	}
}

func TestPublicStackLifecycle(t *testing.T) {
	f, _ := NewPacketFlow(16)
	stack, err := NewPacketStack(f)
	if err != nil {
		t.Fatal(err)
	}
	if err = stack.Start(); err != nil {
		f.Close()
		t.Fatal(err)
	}
	f.Close()
	if err = stack.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestCloseDiscardsQueuedPackets(t *testing.T) {
	for range 100 {
		flow, _ := NewPacketFlow(1)
		if err := flow.PushInput(testPacket()); err != nil {
			t.Fatal(err)
		}
		if _, err := flow.Write(testPacket()); err != nil {
			t.Fatal(err)
		}
		flow.Close()
		if _, err := flow.Read(make([]byte, MaxPacketSize)); !errors.Is(err, os.ErrClosed) {
			t.Fatal("closed input returned queued packet")
		}
		if _, err := flow.PullOutput(); !errors.Is(err, os.ErrClosed) {
			t.Fatal("closed output returned queued packet")
		}
	}
}
