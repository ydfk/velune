package corebridge

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"sync"
	"sync/atomic"
)

// DefaultTunnelMTU 与 Swift 侧 settings.mtu 严格对齐，降低蜂窝与外层封装下的分片与丢包。
const DefaultTunnelMTU = 1400

// MaxPacketSize 作为最大合法包保护上限，兼容既有单测与 1500 字节路径。
const MaxPacketSize = 1500

var ErrQueueFull = errors.New("packet queue full")
var ErrInvalidPacket = errors.New("invalid IP packet")

// 复用固定容量包缓冲，避免后台持续流量下的高频短期堆分配推高 Go GC 频率。
var packetBufferPool = sync.Pool{
	New: func() any {
		buf := make([]byte, MaxPacketSize)
		return &buf
	},
}

type pooledPacket struct {
	storage *[]byte
	length  int
}

func borrowPacketBuffer(packet []byte) pooledPacket {
	storage := packetBufferPool.Get().(*[]byte)
	n := copy((*storage)[:MaxPacketSize], packet)
	return pooledPacket{storage: storage, length: n}
}

func releasePacketBuffer(pkt pooledPacket) {
	if pkt.storage != nil {
		packetBufferPool.Put(pkt.storage)
	}
}

// PacketFlow 只传递原始 IP 包，不包含 Darwin utun 的内部四字节头。
// 队列有界；读写等待均可由 Close 唤醒，不依赖 Swift 回调的生命周期。
type PacketFlow struct {
	incoming      chan pooledPacket
	outgoing      chan pooledPacket
	closed        chan struct{}
	once          sync.Once
	mutex         sync.Mutex
	outgoingDrops atomic.Int64
}

func NewPacketFlow(capacity int) (*PacketFlow, error) {
	if capacity < 1 || capacity > 1024 {
		return nil, errors.New("invalid queue capacity")
	}
	return &PacketFlow{
		incoming: make(chan pooledPacket, capacity),
		outgoing: make(chan pooledPacket, capacity),
		closed:   make(chan struct{}),
	}, nil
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

func (f *PacketFlow) enqueue(queue chan pooledPacket, packet []byte) error {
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
	pooled := borrowPacketBuffer(packet)
	select {
	case <-f.closed:
		releasePacketBuffer(pooled)
		return os.ErrClosed
	case queue <- pooled:
		return nil
	default:
		releasePacketBuffer(pooled)
		return ErrQueueFull
	}
}

// PushInput 将系统 PacketFlow 读到的数据送往内核；满队列显式报错。
func (f *PacketFlow) PushInput(packet []byte) error { return f.enqueue(f.incoming, packet) }

func (f *PacketFlow) Read(buffer []byte) (int, error) {
	select {
	case <-f.closed:
		return 0, os.ErrClosed
	case pkt := <-f.incoming:
		defer releasePacketBuffer(pkt)
		select {
		case <-f.closed:
			return 0, os.ErrClosed
		default:
		}
		data := (*pkt.storage)[:pkt.length]
		if len(buffer) < len(data) {
			return 0, io.ErrShortBuffer
		}
		return copy(buffer, data), nil
	}
}

// Write 接收协议栈回包；当出队已满时按网卡语义静默丢包并累加诊断计数，避免写循环反复报错。
func (f *PacketFlow) Write(packet []byte) (int, error) {
	err := f.enqueue(f.outgoing, packet)
	if errors.Is(err, ErrQueueFull) {
		f.outgoingDrops.Add(1)
		return len(packet), nil
	}
	if err != nil {
		return 0, err
	}
	return len(packet), nil
}

// OutgoingDrops 返回因回包队列已满被丢弃的累计包数。
func (f *PacketFlow) OutgoingDrops() int64 {
	return f.outgoingDrops.Load()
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
	case pkt := <-f.outgoing:
		defer releasePacketBuffer(pkt)
		select {
		case <-f.closed:
			return nil, os.ErrClosed
		default:
		}
		// 复制独立切片返回，避免调用方长期持有缓冲时与缓冲池产生竞争。
		return append([]byte(nil), (*pkt.storage)[:pkt.length]...), nil
	}
}

// PullBatch 阻塞等待首包后，非阻塞地连续取出最多 maxPackets 个回包写入 dst，
// lengths 记录各包字节长度；当 dst 剩余空间不足 MaxPacketSize 时停止取出，确保不丢包不越界。
func (f *PacketFlow) PullBatch(ctx context.Context, dst []byte, lengths []int32, maxPackets int) (int, error) {
	if maxPackets < 1 || len(lengths) < maxPackets || len(dst) < MaxPacketSize {
		return 0, io.ErrShortBuffer
	}
	select {
	case <-f.closed:
		return 0, os.ErrClosed
	case <-ctx.Done():
		return 0, ctx.Err()
	case pkt := <-f.outgoing:
		select {
		case <-f.closed:
			releasePacketBuffer(pkt)
			return 0, os.ErrClosed
		default:
		}
		n := copy(dst, (*pkt.storage)[:pkt.length])
		releasePacketBuffer(pkt)
		lengths[0] = int32(n)
		count := 1
		offset := n

		for count < maxPackets && len(dst)-offset >= MaxPacketSize {
			select {
			case <-f.closed:
				return count, nil
			case next := <-f.outgoing:
				select {
				case <-f.closed:
					releasePacketBuffer(next)
					return count, nil
				default:
				}
				m := copy(dst[offset:], (*next.storage)[:next.length])
				releasePacketBuffer(next)
				lengths[count] = int32(m)
				offset += m
				count++
			default:
				return count, nil
			}
		}
		return count, nil
	}
}

func (f *PacketFlow) Close() error {
	f.mutex.Lock()
	defer f.mutex.Unlock()
	f.once.Do(func() {
		close(f.closed)
		// 排空尚未消费的池化切片，及时归还到缓冲池避免泄漏。
		for {
			select {
			case pkt := <-f.incoming:
				releasePacketBuffer(pkt)
			default:
				goto drainOutgoing
			}
		}
	drainOutgoing:
		for {
			select {
			case pkt := <-f.outgoing:
				releasePacketBuffer(pkt)
			default:
				return
			}
		}
	})
	return nil
}
