"""iOS Geo 原始中间列表清理与 Darwin 双栈 UDP 物理网卡绑定修复补丁。"""
IOS_RUNTIME_PATCHES = [
    {
        "source": "component/geodata/utils.go",
        "sha256": "4cbebef691b9fc9d6df48f8bf5dc9b313f3738c5370b401a7d604387aaad2666",
        "patch": "0009-ios-geodata-and-darwin-bind.patch",
        "format": True,
        "replacements": [
            (
                "func ClearGeoSiteCache() {\n"
                "\tloadGeoSiteMatcherListSF.Reset()\n"
                "\tloadGeoSiteMatcherSF.Reset()\n"
                "}",
                "func ClearGeoSiteCache() {\n"
                "\tloadGeoSiteMatcherListSF.Reset()\n"
                "\tloadGeoSiteMatcherSF.Reset()\n"
                "}\n\n"
                "// ClearGeoSiteRawListCache 仅释放未编译的原始 []*router.Domain 中间切片，保留已编译的 SuccinctMatcherGroup 缓存。\n"
                "func ClearGeoSiteRawListCache() {\n"
                "\tloadGeoSiteMatcherListSF.Reset()\n"
                "}",
                1,
            ),
        ],
    },
    {
        "source": "component/dialer/bind_darwin.go",
        "sha256": "637eb505044b11001c09ac028ce61ddc8e4646e163762b61d28cd589e29fe51e",
        "patch": "0009-ios-geodata-and-darwin-bind.patch",
        "format": True,
        "replacements": [
            (
                '"net/netip"\n\t"syscall"',
                '"net/netip"\n\t"strings"\n\t"syscall"',
                1,
            ),
            (
                "func bindControl(ifaceIdx int) controlFn {\n"
                "\treturn func(ctx context.Context, network, address string, c syscall.RawConn) (err error) {\n"
                "\t\taddrPort, err := netip.ParseAddrPort(address)\n"
                "\t\tif err == nil && !addrPort.Addr().IsGlobalUnicast() {\n"
                "\t\t\treturn\n"
                "\t\t}",
                "func bindControl(ifaceIdx int, rAddrPort netip.AddrPort) controlFn {\n"
                "\treturn func(ctx context.Context, network, address string, c syscall.RawConn) (err error) {\n"
                "\t\taddrPort, parseErr := netip.ParseAddrPort(address)\n"
                "\t\tif parseErr == nil && !addrPort.Addr().IsUnspecified() && !addrPort.Addr().IsGlobalUnicast() {\n"
                "\t\t\treturn\n"
                "\t\t}\n"
                "\t\tif (parseErr != nil || addrPort.Addr().IsUnspecified()) && rAddrPort.Addr().IsValid() && !rAddrPort.Addr().IsGlobalUnicast() {\n"
                "\t\t\treturn\n"
                "\t\t}",
                1,
            ),
            (
                "func bindIfaceToDialer(ifaceName string, dialer *net.Dialer, _ string, _ netip.Addr) error {\n"
                "\tifaceObj, err := iface.ResolveInterface(ifaceName)\n"
                "\tif err != nil {\n"
                "\t\treturn err\n"
                "\t}\n\n"
                "\taddControlToDialer(dialer, bindControl(ifaceObj.Index))\n"
                "\treturn nil\n"
                "}\n\n"
                "func bindIfaceToListenConfig(ifaceName string, lc *net.ListenConfig, _, address string, rAddrPort netip.AddrPort) (string, error) {\n"
                "\tifaceObj, err := iface.ResolveInterface(ifaceName)\n"
                "\tif err != nil {\n"
                "\t\treturn \"\", err\n"
                "\t}\n\n"
                "\taddControlToListenConfig(lc, bindControl(ifaceObj.Index))\n"
                "\treturn address, nil\n"
                "}\n\n"
                "func ParseNetwork(network string, addr netip.Addr) string {\n"
                "\treturn network\n"
                "}",
                "func bindIfaceToDialer(ifaceName string, dialer *net.Dialer, _ string, destination netip.Addr) error {\n"
                "\tifaceObj, err := iface.ResolveInterface(ifaceName)\n"
                "\tif err != nil {\n"
                "\t\treturn err\n"
                "\t}\n\n"
                "\taddControlToDialer(dialer, bindControl(ifaceObj.Index, netip.AddrPortFrom(destination, 0)))\n"
                "\treturn nil\n"
                "}\n\n"
                "func bindIfaceToListenConfig(ifaceName string, lc *net.ListenConfig, _, address string, rAddrPort netip.AddrPort) (string, error) {\n"
                "\tifaceObj, err := iface.ResolveInterface(ifaceName)\n"
                "\tif err != nil {\n"
                "\t\treturn \"\", err\n"
                "\t}\n\n"
                "\taddControlToListenConfig(lc, bindControl(ifaceObj.Index, rAddrPort))\n"
                "\treturn address, nil\n"
                "}\n\n"
                "func ParseNetwork(network string, addr netip.Addr) string {\n"
                "\tif !strings.HasSuffix(network, \"4\") && !strings.HasSuffix(network, \"6\") && addr.IsValid() {\n"
                "\t\tif addr.Unmap().Is6() {\n"
                "\t\t\treturn network + \"6\"\n"
                "\t\t}\n"
                "\t\treturn network + \"4\"\n"
                "\t}\n"
                "\treturn network\n"
                "}",
                1,
            ),
        ],
    },
]
