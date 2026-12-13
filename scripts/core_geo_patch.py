"""显式 MMDB 读取器所有权"""
GEO_READER_PATCH = {'format': True,
 'patch': '0007-embedded-mmdb-readers.patch',
 'replacements': [['"sync"\n', '"errors"\n\t"sync"\n', 1],
                  ['\tipReader  IPReader', '\tembeddedReadersMutex sync.Mutex\n\tipReader  IPReader', 1],
                  ['func ReloadASN() {\n\tmihomoOnce.Reset(&asnOnce)\n}\n',
                   'func ReloadASN() {\n'
                   '\tmihomoOnce.Reset(&asnOnce)\n'
                   '}\n'
                   '\n'
                   '// BindReaders 只供嵌入方在无活跃 MMDB 访问时使用；绑定前和释放前都必须排空旧工作。\n'
                   '// 读取器由调用者预先验证，成功后由返回的幂等释放函数关闭；普通懒加载路径保持原样。\n'
                   'func BindReaders(ip, asn *maxminddb.Reader) (func(), error) {\n'
                   '\tembeddedReadersMutex.Lock()\n'
                   '\tdefer embeddedReadersMutex.Unlock()\n'
                   '\tif ip == nil && asn == nil { return nil, errors.New("no embedded MMDB readers") }\n'
                   '\tif ipReader.Reader != nil || asnReader.Reader != nil {\n'
                   '\t\treturn nil, errors.New("previous MMDB readers have not been released")\n'
                   '\t}\n'
                   '\tif ip != nil {\n'
                   '\t\tipOnce = sync.Once{}\n'
                   '\t\tipOnce.Do(func() {\n'
                   '\t\t\tipReader = IPReader{Reader: ip}\n'
                   '\t\t\tswitch ip.Metadata.DatabaseType {\n'
                   '\t\t\tcase "sing-geoip": ipReader.databaseType = typeSing\n'
                   '\t\t\tcase "Meta-geoip0": ipReader.databaseType = typeMetaV0\n'
                   '\t\t\tdefault: ipReader.databaseType = typeMaxmind\n'
                   '\t\t\t}\n'
                   '\t\t})\n'
                   '\t}\n'
                   '\tif asn != nil {\n'
                   '\t\tasnOnce = sync.Once{}\n'
                   '\t\tasnOnce.Do(func() { asnReader = ASNReader{Reader: asn} })\n'
                   '\t}\n'
                   '\tvar releaseOnce sync.Once\n'
                   '\treturn func() {\n'
                   '\t\treleaseOnce.Do(func() {\n'
                   '\t\t\tembeddedReadersMutex.Lock()\n'
                   '\t\t\tdefer embeddedReadersMutex.Unlock()\n'
                   '\t\t\tif ip != nil { _ = ip.Close() }\n'
                   '\t\t\tif asn != nil && asn != ip { _ = asn.Close() }\n'
                   '\t\t\tipReader, asnReader = IPReader{}, ASNReader{}\n'
                   '\t\t\tipOnce, asnOnce = sync.Once{}, sync.Once{}\n'
                   '\t\t})\n'
                   '\t}, nil\n'
                   '}\n',
                   1]],
 'sha256': 'dbd44b54b7cf672e80f9c2d229ecd5a4e0441b1a1e2fd74cf6fd07c059f75c63',
 'source': 'component/mmdb/mmdb.go'}
