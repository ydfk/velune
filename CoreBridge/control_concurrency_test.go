package corebridge

import (
	"sync"
	"testing"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/tunnel"
)

func TestConcurrentControlStateReadsAndWrites(t *testing.T) {
	content := []byte("mode: rule\nproxies:\n  - {name: A, type: direct}\n  - {name: B, type: direct}\nproxy-groups:\n  - name: Choice\n    type: select\n    proxies: [A, B]\nrules: [\"MATCH,Choice\"]\n")
	runtime, err := StartRuntime(content, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	selector := runtime.configuration.Proxies["Choice"].Adapter().(*outboundgroup.Selector)
	start := make(chan struct{})
	var group sync.WaitGroup
	group.Add(2)
	go func() {
		defer group.Done()
		<-start
		for index := 0; index < 3000; index++ {
			tunnel.SetMode(tunnel.Direct)
			_ = selector.Set("A")
			tunnel.SetMode(tunnel.Rule)
			_ = selector.Set("B")
		}
	}()
	go func() {
		defer group.Done()
		<-start
		for index := 0; index < 6000; index++ {
			_ = tunnel.Mode()
			_ = selector.Now()
		}
	}()
	close(start)
	group.Wait()
}
