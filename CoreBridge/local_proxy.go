package corebridge

import (
	"errors"
	"fmt"
	"net"
	"sync"
	"syscall"
	"time"

	N "github.com/metacubex/mihomo/common/net"
	"github.com/metacubex/mihomo/listener/auth"
	inboundhttp "github.com/metacubex/mihomo/listener/http"
	"github.com/metacubex/mihomo/listener/socks"
	"github.com/metacubex/mihomo/transport/socks4"
	"github.com/metacubex/mihomo/transport/socks5"
	"github.com/metacubex/mihomo/tunnel"
)

var ErrPortInUse = errors.New("local proxy port is already in use")

// 本地混合代理支持 HTTP、HTTPS CONNECT 与 SOCKS4/5。
type localProxy struct {
	listener net.Listener
	mu       sync.Mutex
	stopped  bool
	clients  map[net.Conn]struct{}
	workers  sync.WaitGroup
}

func StartLocalProxy(content []byte, directory string) (*Runtime, int, error) {
	return StartLocalProxyWithOptions(content, directory, 0, false)
}

func StartLocalProxyWithOptions(content []byte, directory string, port int, allowLAN bool) (*Runtime, int, error) {
	current, err := startCoreWithOptions(content, directory, "", func(int) {}, true, port, allowLAN)
	if err != nil {
		return nil, 0, err
	}
	return current, current.proxy.listener.Addr().(*net.TCPAddr).Port, nil
}

func bindLocalProxy(port int, allowLAN bool) (*localProxy, error) {
	if port < 0 || port > 65535 {
		return nil, ErrConfiguration
	}
	host := "127.0.0.1"
	if allowLAN {
		host = "0.0.0.0"
	}
	listener, err := net.Listen("tcp4", fmt.Sprintf("%s:%d", host, port))
	if err != nil {
		if errors.Is(err, syscall.EADDRINUSE) {
			return nil, ErrPortInUse
		}
		return nil, err
	}
	return &localProxy{listener: listener, clients: make(map[net.Conn]struct{})}, nil
}

func (p *localProxy) serve() {
	for {
		client, err := p.listener.Accept()
		if err != nil {
			return
		}
		p.mu.Lock()
		if p.stopped || len(p.clients) >= 1024 {
			p.mu.Unlock()
			client.Close()
			continue
		}
		p.clients[client] = struct{}{}
		p.workers.Add(1)
		p.mu.Unlock()
		go func() {
			defer p.workers.Done()
			bufConn := N.NewBufferedConn(client)
			head, peekErr := bufConn.Peek(1)
			if peekErr == nil {
				switch head[0] {
				case socks4.Version:
					socks.HandleSocks4(bufConn, tunnel.Tunnel, auth.Nil)
				case socks5.Version:
					socks.HandleSocks5(bufConn, tunnel.Tunnel, auth.Nil)
				default:
					inboundhttp.HandleConn(bufConn, tunnel.Tunnel, auth.Nil)
				}
			} else {
				client.Close()
			}
			p.mu.Lock()
			delete(p.clients, client)
			p.mu.Unlock()
		}()
	}
}

func (p *localProxy) close() {
	p.mu.Lock()
	p.stopped = true
	p.listener.Close()
	for c := range p.clients {
		c.Close()
	}
	p.mu.Unlock()
	if !waitGroupWithTimeout(&p.workers, stopPacketDrainTimeout) {
		closeTrackedConnections()
		waitGroupWithTimeout(&p.workers, time.Second)
	}
}
