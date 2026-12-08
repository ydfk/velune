package corebridge

import (
	"sync"
	"testing"

	"github.com/metacubex/mihomo/common/queue"
)

// 复现健康检查写历史时，自动组读取最后延迟的竞争；不启动任何网络请求。
func TestDelayHistoryQueueConcurrentAccess(t *testing.T) {
	history := queue.New[int](10)
	var jobs sync.WaitGroup
	jobs.Add(2)
	go func() {
		defer jobs.Done()
		for index := 0; index < 1000; index++ {
			history.Put(index)
			if history.Len() > 10 {
				history.Pop()
			}
		}
	}()
	go func() {
		defer jobs.Done()
		for index := 0; index < 2000; index++ {
			_ = history.Last()
			_ = history.Copy()
		}
	}()
	jobs.Wait()
}
