package corebridge

import (
	"github.com/metacubex/mihomo/listener/auth"
	inboundhttp "github.com/metacubex/mihomo/listener/http"
	"github.com/metacubex/mihomo/tunnel"
	"net"
	"sync"
)

// 系统代理只开放回环 HTTP 和 HTTPS CONNECT，由系统分配空闲端口。
type localProxy struct {
	listener net.Listener
	mu       sync.Mutex
	stopped  bool
	clients  map[net.Conn]struct{}
	workers  sync.WaitGroup
}

func StartLocalProxy(content []byte, directory string) (*Runtime, int, error) {
	current, err := startCore(content, directory, "", func(int) {}, true)
	if err != nil {
		return nil, 0, err
	}
	return current, current.proxy.listener.Addr().(*net.TCPAddr).Port, nil
}

func bindLocalProxy() (*localProxy, error) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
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
			inboundhttp.HandleConn(client, tunnel.Tunnel, auth.Nil)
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
	p.workers.Wait()
}
