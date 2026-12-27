"""iOS 健康检查懒启动与全局并发上限补丁；串联在 0006 异步工作排空补丁之后。"""
HEALTHCHECK_PATCH = {
    "source": "adapter/provider/healthcheck.go",
    "sha256": "b3108ef1530c2bb28ff75928c64dc7150e68e2bb38f4f82e110ebdaff1801c64",
    "baseSHA256": "c7eccd9d3b4a75e761302bc20ad4fb4b88ae9c60a3623b2dc4703b8472c22791",
    "patch": "0008-ios-healthcheck-concurrency.patch",
    "format": True,
    "replacements": [
        (
            '"context"\n\t"strings"',
            '"context"\n\t"runtime"\n\t"strings"',
            1,
        ),
        (
            '"sync"\n\t"time"',
            '"sync"\n\tstdAtomic "sync/atomic"\n\t"time"',
            1,
        ),
        (
            "type HealthCheck struct {",
            "// iosHealthCheckSem 限制 iOS 进程内同时进行的健康检查握手数量，避免启动或唤醒时瞬时压爆 50 MiB 内存上限。\n"
            "var iosHealthCheckSem = make(chan struct{}, 4)\n\n"
            "type HealthCheck struct {",
            1,
        ),
        (
            "\ttimeout        time.Duration\n}",
            "\ttimeout        time.Duration\n\tstarted        stdAtomic.Bool\n\ttouchedOnce    stdAtomic.Bool\n}",
            1,
        ),
        (
            "func (hc *HealthCheck) process() {\n"
            "\tticker := time.NewTicker(hc.interval)\n"
            "\tgo hc.check()",
            "func (hc *HealthCheck) process() {\n"
            "\thc.started.Store(true)\n"
            "\tticker := time.NewTicker(hc.interval)\n"
            "\tif !hc.lazy {\n"
            "\t\tgo hc.check()\n"
            "\t}",
            1,
        ),
        (
            "func (hc *HealthCheck) touch() {\n"
            "\thc.lastTouch.Store(time.Now())\n"
            "}",
            "func (hc *HealthCheck) touch() {\n"
            "\thc.lastTouch.Store(time.Now())\n"
            "\tif hc.lazy && hc.auto() && hc.started.Load() && hc.touchedOnce.CompareAndSwap(false, true) {\n"
            "\t\tgo hc.check()\n"
            "\t}\n"
            "}",
            1,
        ),
        (
            "\t\tb.SetLimit(10)",
            "\t\tlimit := 10\n"
            "\t\tif runtime.GOOS == \"ios\" {\n"
            "\t\t\tlimit = 4\n"
            "\t\t}\n"
            "\t\tb.SetLimit(limit)",
            1,
        ),
        (
            "\t\tb.Go(func() error {\n"
            "\t\t\tctx, cancel := context.WithTimeout(hc.ctx, hc.timeout)",
            "\t\tb.Go(func() error {\n"
            "\t\t\tif runtime.GOOS == \"ios\" {\n"
            "\t\t\t\tselect {\n"
            "\t\t\t\tcase iosHealthCheckSem <- struct{}{}:\n"
            "\t\t\t\t\tdefer func() { <-iosHealthCheckSem }()\n"
            "\t\t\t\tcase <-hc.ctx.Done():\n"
            "\t\t\t\t\treturn nil\n"
            "\t\t\t\t}\n"
            "\t\t\t}\n"
            "\t\t\tctx, cancel := context.WithTimeout(hc.ctx, hc.timeout)",
            1,
        ),
    ],
}
