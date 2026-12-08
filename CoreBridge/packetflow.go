package corebridge

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"sync"
)

const MaxPacketSize = 1500

var ErrQueueFull = errors.New("packet queue full")
var ErrInvalidPacket = errors.New("invalid IP packet")

// PacketFlow 只传递原始 IP 包，不包含 Darwin utun 的内部四字节头。
// 队列有界；读写等待均可由 Close 唤醒，不依赖 Swift 回调的生命周期。
type PacketFlow struct {
	incoming chan []byte
	outgoing chan []byte
	closed   chan struct{}
	once     sync.Once
	mutex    sync.Mutex
}

func NewPacketFlow(capacity int) (*PacketFlow, error) {
	if capacity < 1 || capacity > 1024 {
		return nil, errors.New("invalid queue capacity")
	}
	return &PacketFlow{incoming: make(chan []byte, capacity), outgoing: make(chan []byte, capacity), closed: make(chan struct{})}, nil
}

func validPacket(packet []byte) bool {
	if len(packet) < 20 || len(packet) > MaxPacketSize {
		return false
	}
	switch packet[0] >> 4 {
	case 4:
		return int(packet[0]&15)*4 >= 20 && int(packet[0]&15)*4 <= len(packet) && int(binary.BigEndian.Uint16(packet[2:4])) == len(packet)
	case 6:
		return len(packet) >= 40 && int(binary.BigEndian.Uint16(packet[4:6]))+40 == len(packet)
	default:
		return false
	}
}

func (f *PacketFlow) enqueue(queue chan []byte, packet []byte) error {
	f.mutex.Lock()
	defer f.mutex.Unlock()
	select {
	case <-f.closed:
		return os.ErrClosed
	default:
	}
	if !validPacket(packet) {
		return ErrInvalidPacket
	}
	copied := append([]byte(nil), packet...)
	select {
	case <-f.closed:
		return os.ErrClosed
	case queue <- copied:
		return nil
	default:
		return ErrQueueFull
	}
}

// PushInput 将系统 PacketFlow 读到的数据送往内核；满队列显式报错。
func (f *PacketFlow) PushInput(packet []byte) error { return f.enqueue(f.incoming, packet) }

func (f *PacketFlow) Read(buffer []byte) (int, error) {
	select {
	case <-f.closed:
		return 0, os.ErrClosed
	case packet := <-f.incoming:
		select {
		case <-f.closed:
			return 0, os.ErrClosed
		default:
		}
		if len(buffer) < len(packet) {
			return 0, io.ErrShortBuffer
		}
		return copy(buffer, packet), nil
	}
}

func (f *PacketFlow) Write(packet []byte) (int, error) {
	if err := f.enqueue(f.outgoing, packet); err != nil {
		return 0, err
	}
	return len(packet), nil
}

// PullOutput 在专用工作队列等待，不能从主线程同步调用。
func (f *PacketFlow) PullOutput() ([]byte, error) {
	return f.PullOutputContext(context.Background())
}

func (f *PacketFlow) PullOutputContext(ctx context.Context) ([]byte, error) {
	select {
	case <-f.closed:
		return nil, os.ErrClosed
	case <-ctx.Done():
		return nil, ctx.Err()
	case packet := <-f.outgoing:
		select {
		case <-f.closed:
			return nil, os.ErrClosed
		default:
		}
		return packet, nil
	}
}

func (f *PacketFlow) Close() error {
	f.mutex.Lock()
	defer f.mutex.Unlock()
	f.once.Do(func() { close(f.closed) })
	return nil
}
