"""固定上游的必要并发补丁；每一处替换都检查原文与出现次数。"""
PATCH_RULES = [
    {
        "source": "log/log.go",
        "sha256": "5ed821bf17536b7a012506baa1fe00550451c81b7f36e291799234ccdd7940df",
        "patch": "0001-atomic-log-level.patch",
        "replacements": [
            ('"os"\n', '"os"\n\t"sync/atomic"\n', 1),
            ("level  = INFO", "level  atomic.Int32", 1),
            ("func init() {\n", "func init() {\n\tlevel.Store(int32(INFO))\n", 1),
            ("return level\n", "return LogLevel(level.Load())\n", 1),
            ("level = newLevel", "level.Store(int32(newLevel))", 1),
            ("data.LogLevel < level", "data.LogLevel < Level()", 1),
        ],
    },
    {
        "source": "tunnel/tunnel.go",
        "sha256": "bd0818dddd04779aad3f078819b3ca050bd8bdce29ba57e5a377770539278596",
        "patch": "0002-atomic-tunnel-mode.patch",
        "format": True,
        "replacements": [
            ("mode = Rule", "mode = atomic.NewInt32Enum(Rule)", 1),
            ("return mode\n", "return mode.Load()\n", 1),
            ("mode = m\n", "mode.Store(m)\n", 1),
            ("switch mode {", "switch Mode() {", 1),
            ("case mode == Global:", "case Mode() == Global:", 1),
            ("case mode == Direct:", "case Mode() == Direct:", 1),
        ],
    },
    {
        "source": "adapter/outboundgroup/selector.go",
        "sha256": "db50ca838305e1fef4cad4b1d2a070b7043af6a61ef1192bf5516cb9553b6019",
        "patch": "0003-atomic-selector-choice.patch",
        "format": True,
        "replacements": [
            ('C "github.com/metacubex/mihomo/constant"', '"github.com/metacubex/mihomo/common/atomic"\n\tC "github.com/metacubex/mihomo/constant"', 1),
            ("selected   string", "selected   atomic.TypedValue[string]", 1),
            ("s.selected = name", "s.selected.Store(name)", 2),
            ("proxy.Name() == s.selected {", "proxy.Name() == s.selected.Load() {", 1),
            ("selected:   selectorOption.DefaultSelected,", "selected:   atomic.NewTypedValue(selectorOption.DefaultSelected),", 1),
        ],
    },
    {'source': 'common/queue/queue.go',
     'sha256': 'dce56d5c8e57c4a5df35c2960ced52ee19b4441864e9908692c3321be84e71de',
     'patch': '0004-lock-queue-empty-check.patch',
     'format': True,
     'replacements': [('func (q *Queue[T]) Pop() (head T) {\n'
                       '\tif len(q.items) == 0 {\n'
                       '\t\treturn\n'
                       '\t}\n'
                       '\n'
                       '\tq.lock.Lock()\n'
                       '\thead = q.items[0]\n'
                       '\tq.items = q.items[1:]\n'
                       '\tq.lock.Unlock()\n'
                       '\treturn head\n'
                       '}',
                       'func (q *Queue[T]) Pop() (head T) {\n'
                       '\tq.lock.Lock()\n'
                       '\tdefer q.lock.Unlock()\n'
                       '\tif len(q.items) == 0 {\n'
                       '\t\treturn\n'
                       '\t}\n'
                       '\n'
                       '\thead = q.items[0]\n'
                       '\tq.items = q.items[1:]\n'
                       '\treturn head\n'
                       '}',
                       1),
                      ('func (q *Queue[T]) Last() (last T) {\n'
                       '\tif len(q.items) == 0 {\n'
                       '\t\treturn\n'
                       '\t}\n'
                       '\n'
                       '\tq.lock.RLock()\n'
                       '\tlast = q.items[len(q.items)-1]\n'
                       '\tq.lock.RUnlock()\n'
                       '\treturn last\n'
                       '}',
                       'func (q *Queue[T]) Last() (last T) {\n'
                       '\tq.lock.RLock()\n'
                       '\tdefer q.lock.RUnlock()\n'
                       '\tif len(q.items) == 0 {\n'
                       '\t\treturn\n'
                       '\t}\n'
                       '\n'
                       '\tlast = q.items[len(q.items)-1]\n'
                       '\treturn last\n'
                       '}',
                       1)]},

]

# TUIC 的已关闭连接指针保持不可变，关闭状态使用原子值。
PATCH_RULES.append({'source': 'transport/tuic/v5/packet.go',
 'sha256': '714cc1e86fa9b4af2527f6badc614ed0faa95914d95daf435dff1dfc78324825',
 'patch': '0005-tuic-packet-close-race.patch',
 'format': True,
 'replacements': [('closed    bool', 'closed    atomic.Bool', 1),
                  ('q.closed = true', 'q.closed.Store(true)', 1),
                  ('\n\t\tq.inputConn = nil', '', 1),
                  ('if q.closed {', 'if q.closed.Load() {', 1)]})

from core_packet_session_patch import PACKET_SESSION_PATCH, PACKET_SESSION_DNS_PATCHES
PATCH_RULES.append(PACKET_SESSION_PATCH)
PATCH_RULES.extend(PACKET_SESSION_DNS_PATCHES)

from core_geo_patch import GEO_READER_PATCH
PATCH_RULES.append(GEO_READER_PATCH)

from core_healthcheck_patch import HEALTHCHECK_PATCH
PATCH_RULES.append(HEALTHCHECK_PATCH)

from core_ios_runtime_patch import IOS_RUNTIME_PATCHES
PATCH_RULES.extend(IOS_RUNTIME_PATCHES)
