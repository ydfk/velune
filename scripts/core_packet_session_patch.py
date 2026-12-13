"""嵌入会话取消与排空，包含 DoT 实际交换工作和活动连接。"""
PACKET_SESSION_PATCH = {'source': 'tunnel/tunnel.go',
 'sha256': 'bd0818dddd04779aad3f078819b3ca050bd8bdce29ba57e5a377770539278596',
 'patch': '0006-packet-session-drain.patch',
 'format': True,
 'baseSHA256': '4293b2570867fa0d9270697dd99cb76e75a9023f14e58e8ccf06b90dcd7a2ce0',
 'replacements': [('type tunnel struct{}',
                   '\n'
                   'type PacketSession struct {\n'
                   '    mutex sync.Mutex\n'
                   '    context context.Context\n'
                   '    cancel context.CancelFunc\n'
                   '    jobs sync.WaitGroup\n'
                   '    closing bool\n'
                   '    done chan struct{}\n'
                   '    doneOnce sync.Once\n'
                   '}\n'
                   'var packetSessionMutex sync.Mutex\n'
                   'var currentPacketSession *PacketSession\n'
                   '\n'
                   '// BeginPacketSession 由嵌入方在旧会话排空后、接收新包之前调用。\n'
                   'func BeginPacketSession() (*PacketSession, error) {\n'
                   '    packetSessionMutex.Lock()\n'
                   '    defer packetSessionMutex.Unlock()\n'
                   '    if currentPacketSession != nil {\n'
                   '        select {\n'
                   '        case <-currentPacketSession.done:\n'
                   '        default:\n'
                   '            return nil, errors.New("previous packet session has not drained")\n'
                   '        }\n'
                   '    }\n'
                   '    ctx, cancel := context.WithCancel(context.Background())\n'
                   '    session := &PacketSession{context: ctx, cancel: cancel, done: make(chan struct{})}\n'
                   '    session.context = resolver.WithAsyncWorkTracker(ctx, session)\n'
                   '    resolver.SetAsyncWorkContext(session.context)\n'
                   '    currentPacketSession = session\n'
                   '    return session, nil\n'
                   '}\n'
                   'func (s *PacketSession) retain() (context.Context, func(), bool) {\n'
                   '    if s == nil { return context.Background(), func(){}, true }\n'
                   '    s.mutex.Lock()\n'
                   '    defer s.mutex.Unlock()\n'
                   '    if s.closing { return s.context, func(){}, false }\n'
                   '    s.jobs.Add(1)\n'
                   '    return s.context, s.jobs.Done, true\n'
                   '}\n'
                   'func retainCurrentPacketSession() (*PacketSession, context.Context, func(), bool) {\n'
                   '    packetSessionMutex.Lock()\n'
                   '    defer packetSessionMutex.Unlock()\n'
                   '    session := currentPacketSession\n'
                   '    ctx, release, ok := session.retain()\n'
                   '    return session, ctx, release, ok\n'
                   '}\n'
                   '// StopAndWait 阻止新增任务，取消拨号并等待队列、转发和清理全部结束。\n'
                   'func (s *PacketSession) Context() context.Context { return s.context }\n'
                   'func (s *PacketSession) Acquire() (context.Context, func(), bool) { return s.retain() }\n'
                   'func (s *PacketSession) Cancel() {\n'
                   '    s.mutex.Lock()\n'
                   '    if !s.closing { s.closing = true; s.cancel() }\n'
                   '    s.mutex.Unlock()\n'
                   '}\n'
                   'func (s *PacketSession) StopAndWait() {\n'
                   '    s.Cancel()\n'
                   '    s.jobs.Wait()\n'
                   '    s.doneOnce.Do(func(){ close(s.done) })\n'
                   '}\n'
                   'type sessionPacketAdapter struct {\n'
                   '    C.PacketAdapter\n'
                   '    session *PacketSession\n'
                   '    release func()\n'
                   '}\n'
                   '\n'
                   'type tunnel struct{}',
                   1),
                  ['func (t tunnel) HandleUDPPacket(packet C.UDPPacket, metadata *C.Metadata) {\n'
                   '\tudpInit.Do(initUDP)',
                   'func (t tunnel) HandleUDPPacket(packet C.UDPPacket, metadata *C.Metadata) {\n'
                   '\tsession, _, release, accepted := retainCurrentPacketSession()\n'
                   '\tif !accepted { packet.Drop(); return }\n'
                   '\tudpInit.Do(initUDP)',
                   1],
                  ['\tpacketAdapter := C.NewPacketAdapter(packet, metadata)',
                   '\tpacketAdapter := &sessionPacketAdapter{C.NewPacketAdapter(packet, metadata), session, '
                   'release}',
                   1],
                  ['case udpQueues[queueNo] <- packetAdapter:\n\tdefault:\n\t\tpacket.Drop()',
                   'case udpQueues[queueNo] <- packetAdapter:\n\tdefault:\n\t\trelease()\n\t\tpacket.Drop()',
                   1],
                  ['func handleUDPConn(packet C.PacketAdapter) {\n\tif !isHandle',
                   'func handleUDPConn(packet C.PacketAdapter) {\n'
                   '    var session *PacketSession\n'
                   '    if framed, ok := packet.(*sessionPacketAdapter); ok {\n'
                   '        session = framed.session\n'
                   '        defer framed.release()\n'
                   '        if session != nil && session.context.Err() != nil { packet.Drop(); return }\n'
                   '    }\n'
                   '    if !isHandle',
                   1],
                  ['\tif !loaded {\n\t\tdial := func()',
                   '\tif !loaded {\n'
                   '\t\tpacketContext, release, accepted := session.retain()\n'
                   '\t\tif !accepted { sender.Close(); natTable.Delete(key); packet.Drop(); return }\n'
                   '\t\tdial := func()',
                   1],
                  ['context.WithTimeout(context.Background(), C.DefaultUDPTimeout)',
                   'context.WithTimeout(packetContext, C.DefaultUDPTimeout)',
                   1],
                  ['\t\t\tgo handleUDPToLocal(writeBackProxy, pc, sender, key, oAddrPort)',
                   '\t\t\treadContext, readDone, accepted := session.retain()\n'
                   '            if !accepted { _ = pc.Close(); return nil, nil, context.Canceled }\n'
                   '            stopRead := context.AfterFunc(readContext, func(){ sender.Close(); _ = '
                   'pc.Close() })\n'
                   '            go func(){\n'
                   '                defer readDone()\n'
                   '                defer stopRead()\n'
                   '                handleUDPToLocal(writeBackProxy, pc, sender, key, oAddrPort)\n'
                   '            }()',
                   1],
                  ['\t\tgo func() {\n\t\t\tpc, proxy, err := dial()',
                   '\t\tgo func() {\n\t\t\tdefer release()\n\t\t\tpc, proxy, err := dial()',
                   1],
                  ['func handleTCPConn(connCtx C.ConnContext) {\n\tif !isHandle',
                   'func handleTCPConn(connCtx C.ConnContext) {\n'
                   '    _, packetContext, release, accepted := retainCurrentPacketSession()\n'
                   '    if !accepted { _ = connCtx.Conn().Close(); return }\n'
                   '    defer release()\n'
                   '    stopConnection := context.AfterFunc(packetContext, func(){ _ = '
                   'connCtx.Conn().Close() })\n'
                   '    defer stopConnection()\n'
                   '    if !isHandle',
                   1],
                  ['context.WithTimeout(context.Background(), C.DefaultTCPTimeout)',
                   'context.WithTimeout(packetContext, C.DefaultTCPTimeout)',
                   1]]}
PACKET_SESSION_DNS_PATCHES = [{'source': 'component/resolver/resolver.go',
  'sha256': 'b3c418fa65fce62a71a73bad7544831d0ca6b7b470a7b809825124a84f8bc9f3',
  'patch': '0006-packet-session-drain.patch',
  'format': True,
  'replacements': [('"context"\n', '"context"\n\t"sync"\n', 1),
                   ('\nvar (\n\t// DefaultResolver aim to resolve ip',
                    '\n'
                    'type AsyncWorkTracker interface {\n'
                    '    Acquire() (context.Context, func(), bool)\n'
                    '}\n'
                    'type asyncWorkTrackerKey struct{}\n'
                    '// WithAsyncWorkTracker 将后台解析任务绑定到嵌入方会话，不改变普通解析器行为。\n'
                    'func WithAsyncWorkTracker(ctx context.Context, tracker AsyncWorkTracker) '
                    'context.Context {\n'
                    '    return context.WithValue(ctx, asyncWorkTrackerKey{}, tracker)\n'
                    '}\n'
                    'func RetainAsyncWork(ctx context.Context) (context.Context, func(), bool) {\n'
                    '    if tracker, ok := ctx.Value(asyncWorkTrackerKey{}).(AsyncWorkTracker); ok { return '
                    'tracker.Acquire() }\n'
                    '    return context.Background(), func(){}, true\n'
                    '}\n'
                    '\n'
                    'var asyncWorkContextMutex sync.RWMutex\n'
                    'var asyncWorkContext context.Context\n'
                    'func SetAsyncWorkContext(ctx context.Context) {\n'
                    '    asyncWorkContextMutex.Lock()\n'
                    '    defer asyncWorkContextMutex.Unlock()\n'
                    '    asyncWorkContext = ctx\n'
                    '}\n'
                    'func AsyncWorkContext() context.Context {\n'
                    '    asyncWorkContextMutex.RLock()\n'
                    '    defer asyncWorkContextMutex.RUnlock()\n'
                    '    if asyncWorkContext == nil { return context.Background() }\n'
                    '    return asyncWorkContext\n'
                    '}\n'
                    '\n'
                    'var (\n'
                    '\t// DefaultResolver aim to resolve ip',
                    1)]},
 {'source': 'dns/resolver.go',
  'sha256': '400765c7dde15950c324ab8fce1a7dc1d7730b3c7f3bff6a85fd64e4238e2b48',
  'patch': '0006-packet-session-drain.patch',
  'format': True,
  'replacements': [('if continueFetch || errors.Is(err, context.DeadlineExceeded) || errors.Is(err, '
                    'context.Canceled) {\n'
                    '\t\t\tgo func() {\n'
                    '\t\t\t\tctx, cancel := context.WithTimeout(context.Background(), '
                    'resolver.DefaultDNSTimeout)',
                    'if continueFetch || errors.Is(err, context.DeadlineExceeded) || errors.Is(err, '
                    'context.Canceled) {\n'
                    '            workContext, done, accepted := resolver.RetainAsyncWork(ctx)\n'
                    '            if !accepted { return }\n'
                    '\t\t\tgo func() {\n'
                    '                defer done()\n'
                    '\t\t\t\tctx, cancel := context.WithTimeout(workContext, resolver.DefaultDNSTimeout)',
                    1),
                   ('fn := func() (result *D.Msg, err error) {\n'
                    '\t\tctx, cancel := context.WithTimeout(context.Background(), '
                    'resolver.DefaultDNSTimeout) // reset timeout in singleflight',
                    'fn := func() (result *D.Msg, err error) {\n'
                    '        workContext, done, accepted := resolver.RetainAsyncWork(ctx)\n'
                    '        if !accepted { return &D.Msg{MsgHdr: D.MsgHdr{Opcode: retryMax}}, '
                    'context.Canceled }\n'
                    '        defer done()\n'
                    '\t\tctx, cancel := context.WithTimeout(workContext, resolver.DefaultDNSTimeout) // '
                    '为共享查询独立计时，仍保留原会话取消。',
                    1),
                   ('default:\n'
                    '\t\t\tgo func() { // start a retrying monitor in background\n'
                    '\t\t\t\tresult := <-ch',
                    'default:\n'
                    '            _, done, accepted := resolver.RetainAsyncWork(ctx)\n'
                    '            if !accepted { return nil, ctx.Err() }\n'
                    '\t\t\tgo func() { // 重试监视器也属于原会话。\n'
                    '                defer done()\n'
                    '\t\t\t\tresult := <-ch',
                    1),
                   ('ch := make(chan *result, 1)\n'
                    '\tgo func() {\n'
                    '\t\tres, _, err := batchExchange(ctx, client, msg)',
                    'ch := make(chan *result, 1)\n'
                    '    _, done, accepted := resolver.RetainAsyncWork(ctx)\n'
                    '    if !accepted { ch <- &result{Error: context.Canceled}; return ch }\n'
                    '\tgo func() {\n'
                    '        defer done()\n'
                    '\t\tres, _, err := batchExchange(ctx, client, msg)',
                    1)]},
 {'source': 'adapter/provider/healthcheck.go',
  'sha256': 'b3108ef1530c2bb28ff75928c64dc7150e68e2bb38f4f82e110ebdaff1801c64',
  'patch': '0006-packet-session-drain.patch',
  'format': True,
  'replacements': [['C "github.com/metacubex/mihomo/constant"',
                    '"github.com/metacubex/mihomo/component/resolver"\n'
                    '\tC "github.com/metacubex/mihomo/constant"',
                    1],
                   ['func (hc *HealthCheck) check() {',
                    'func (hc *HealthCheck) check() {\n'
                    '\t_, done, accepted := resolver.RetainAsyncWork(hc.ctx)\n'
                    '\tif !accepted { return }\n'
                    '\tdefer done()',
                    1],
                   ['context.WithCancel(context.Background())',
                    'context.WithCancel(resolver.AsyncWorkContext())',
                    1]]},
 {'source': 'dns/dot.go',
  'sha256': '0c018bc055d511c0e87dfdc36c64cc4a1dcd88b6f07251a37864820749a62049',
  'patch': '0006-packet-session-drain.patch',
  'format': True,
  'replacements': [["\t// miekg/dns ExchangeContext doesn't respond to context cancel.\n"
                    '\t// this is a workaround',
                    '\t// 保留实际工作所有权；取消外层等待时也必须结束借出的 TLS 连接。\n'
                    '\t_, finish, accepted := resolver.RetainAsyncWork(ctx)\n'
                    '\tif !accepted { return nil, context.Canceled }',
                    1],
                   ['\tgo func() {\n\t\tvar msg *D.Msg',
                    '\tgo func() {\n\t\tdefer finish()\n\t\tvar msg *D.Msg',
                    1],
                   ['\t\t\tmsg, _, err = dClient.ExchangeWithConn(m, dConn)',
                    '\t\t\tactiveConn := conn\n'
                    '            closeDone := make(chan struct{})\n'
                    '            stopClose := context.AfterFunc(ctx, func(){ defer close(closeDone); _ = '
                    'activeConn.Close() })\n'
                    '\t\t\tmsg, _, err = dClient.ExchangeWithConn(m, dConn)\n'
                    '            if !stopClose() { <-closeDone }\n'
                    '            if ctx.Err() != nil { _ = conn.Close(); err = ctx.Err(); return }',
                    1]]}]
