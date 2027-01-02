#!/usr/bin/env python3
"""生成 P1 App 与 Packet Tunnel 工程，无外部生成器依赖。"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]
APP_SOURCES = [
    "Prototypes/Apple/VelunePrototypeApp.swift", "Prototypes/Apple/CloudProbe.swift", "Prototypes/Apple/RuntimeProbe.swift", "Prototypes/Apple/EncryptedDNSProbe.swift", "Prototypes/Apple/LibraryProbe.swift", "Prototypes/Apple/YAMLExportProbe.swift", "Prototypes/Apple/SubscriptionLinkProbe.swift", "Prototypes/Apple/NodeURIProbe.swift", "Apple/App/SubscriptionLinkShareItem.swift", "Apple/App/ProfileYAMLDocument.swift", "Prototypes/Apple/KeychainProbe.swift", "Prototypes/Apple/ResourceProbe.swift", "Prototypes/Apple/MRSProbe.swift", "Prototypes/Apple/GeoProbe.swift", "Prototypes/Apple/GeoProbeVectors.swift", "Prototypes/Apple/LocalAttachmentPreparationProbe.swift", "Prototypes/Apple/DeferredResourceUpdateProbe.swift", "Prototypes/Apple/ConfigurationIssueProbe.swift", "Prototypes/Apple/ControlProbe.swift", "Prototypes/Apple/PreparationProbe.swift", "Prototypes/Apple/SyncJournalProbe.swift", "Prototypes/Apple/CloudTransportProbe.swift", "Prototypes/Apple/BootstrapKeychainProbe.swift", "Prototypes/Apple/LibrarySyncPipelineProbe.swift", "Prototypes/Apple/LibraryInboundProbe.swift", "Prototypes/Apple/BackupProbe.swift",
    "Apple/Shared/PacketRuntime.swift", "Apple/Shared/CoreOperationExecutor.swift", "Apple/Shared/CoreProfileValidator.swift", "Apple/Shared/CoreNodeURIConverter.swift", "Apple/Shared/CoreConfigurationPreparer.swift", "Apple/Shared/PreparedConfigurationService.swift", "Apple/Shared/CoreResourceInventory.swift", "Apple/Shared/CoreResourceRules.swift",
] + [str(path.relative_to(ROOT)) for folder in ["Sources/VeluneConfiguration", "Sources/VeluneSync"] for path in sorted((ROOT/folder).glob("*.swift"))]
MESSAGE_SOURCES = ["Sources/VeluneTunnel/"+name+".swift" for name in ["ConnectionAttemptTrace", "TunnelMessages", "TunnelIdentifiers", "WidgetSnapshot", "CoreControls", "CoreConnections", "CoreLogs", "CoreRules", "DeviceRoutingStore", "DeviceRoutingRuntime", "RoutingPreselection", "RoutingFileLock", "RoutingStartupRestorer"]]
APP_SOURCES += MESSAGE_SOURCES
TUNNEL_SOURCES = MESSAGE_SOURCES + ["Apple/Shared/PacketRuntime.swift", "Sources/VeluneConfiguration/RuntimeSnapshot.swift", "Sources/VeluneConfiguration/SnapshotResources.swift", "Sources/VeluneConfiguration/RuntimeResourceStager.swift"] + [
    str(path.relative_to(ROOT)) for path in sorted((ROOT/"Apple/PacketTunnel").glob("*.swift"))
]
WIDGET_SOURCES = ["Apple/Widget/VeluneWidget.swift", "Apple/Shared/VeluneWidgetIntents.swift", "Sources/VeluneTunnel/WidgetSnapshot.swift", "Sources/VeluneTunnel/TunnelIdentifiers.swift", "Sources/VeluneTunnel/ConnectionAttemptTrace.swift"]

HOST_SOURCES = [str(path.relative_to(ROOT)) for folder in [
    "Apple/App", "Apple/Host", "Apple/Shared", "Sources/VeluneConfiguration", "Sources/VeluneTunnel", "Sources/VeluneSync"
] for path in sorted((ROOT/folder).glob("*.swift"))]


def uid(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()


def proxy_agent(add, refs, products, targets):
    name = "VeluneProxyAgent"
    source = "Apple/ProxyAgent/main.swift"
    config = "Config/dev.velune.proxy.plist"
    refs.append(add(source, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{source}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(config, f'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "{config}"; sourceTree = SOURCE_ROOT;'))
    product = add(name+"product", f'isa = PBXFileReference; explicitFileType = "compiled.mach-o.executable"; path = {name}; sourceTree = BUILT_PRODUCTS_DIR;')
    products.append(product)
    builds = [add(name+path, f'isa = PBXBuildFile; fileRef = {uid(path)};') for path in [source,"Apple/Host/MacProxyIPC.swift"]]
    phase = add(name+"sources", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(builds)}); runOnlyForDeploymentPostprocessing = 0;')
    settings = 'SDKROOT = macosx; ARCHS = arm64; MACOSX_DEPLOYMENT_TARGET = 26.0; SWIFT_VERSION = 5.0; PRODUCT_NAME = VeluneProxyAgent; PRODUCT_BUNDLE_IDENTIFIER = dev.velune.proxy; DEVELOPMENT_TEAM = B6AA23TY3H; CODE_SIGN_STYLE = Automatic; CODE_SIGN_IDENTITY = "Apple Development"; OTHER_CODE_SIGN_FLAGS = "--identifier dev.velune.proxy"; SKIP_INSTALL = YES; ENABLE_HARDENED_RUNTIME = YES;'
    configs = [add(name+mode, f'isa = XCBuildConfiguration; buildSettings = {{ {settings} }}; name = {mode};') for mode in ("Debug","Release")]
    config_list = add(name+"configs", f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
    target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({phase}); buildRules = (); dependencies = (); name = {name}; productName = {name}; productReference = {product}; productType = "com.apple.product-type.tool";')
    targets.append(target)
    dependency = add(name+"dependency", f'isa = PBXTargetDependency; target = {target};')
    phases = []
    for ref, folder, dest in [(product,6,""),(uid(config),1,"Contents/Library/LaunchAgents")]:
        settings_clause = ' settings = { ATTRIBUTES = (CodeSignOnCopy,); };' if folder == 6 else ''
        file = add(name+"copy"+ref, f'isa = PBXBuildFile; fileRef = {ref};{settings_clause}')
        phases.append(add(name+"embed"+ref, f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; files = ({file}); name = "Embed Proxy Agent {folder}"; dstSubfolderSpec = {folder}; dstPath = "{dest}"; runOnlyForDeploymentPostprocessing = 0;'))
    return phases, dependency


def core_worker(add, refs, products, targets):
    name = "VeluneCoreWorker"
    source = "Apple/CoreWorker/main.swift"
    entitlements = "Config/VeluneCoreWorker.entitlements"
    refs.append(add(source, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{source}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(entitlements, f'isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = "{entitlements}"; sourceTree = SOURCE_ROOT;'))
    product = add(name+"product", f'isa = PBXFileReference; explicitFileType = "compiled.mach-o.executable"; path = {name}; sourceTree = BUILT_PRODUCTS_DIR;')
    products.append(product)
    build = add(name+source, f'isa = PBXBuildFile; fileRef = {uid(source)};')
    phase = add(name+"sources", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({build}); runOnlyForDeploymentPostprocessing = 0;')
    settings = 'SDKROOT = macosx; ARCHS = arm64; MACOSX_DEPLOYMENT_TARGET = 26.0; SWIFT_VERSION = 6.0; SWIFT_STRICT_CONCURRENCY = complete; PRODUCT_NAME = VeluneCoreWorker; PRODUCT_BUNDLE_IDENTIFIER = dev.velune.coreworker; DEVELOPMENT_TEAM = B6AA23TY3H; CODE_SIGN_STYLE = Automatic; CODE_SIGN_IDENTITY = "Apple Development"; CODE_SIGN_ENTITLEMENTS = "Config/VeluneCoreWorker.entitlements"; SWIFT_OBJC_BRIDGING_HEADER = "$(SRCROOT)/Prototypes/Apple/Bridge.h"; OTHER_LDFLAGS = "$(inherited) $(SRCROOT)/artifacts/core/macos/libVeluneCore.dylib -lresolv -framework Security -framework CoreFoundation"; LD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks"; SKIP_INSTALL = YES; ENABLE_HARDENED_RUNTIME = YES;'
    configs = [add(name+mode, f'isa = XCBuildConfiguration; buildSettings = {{ {settings} }}; name = {mode};') for mode in ("Debug", "Release")]
    config_list = add(name+"configs", f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
    target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({phase}); buildRules = (); dependencies = (); name = {name}; productName = {name}; productReference = {product}; productType = "com.apple.product-type.tool";')
    targets.append(target)
    dependency = add(name+"dependency", f'isa = PBXTargetDependency; target = {target};')
    file = add(name+"copy"+product, f'isa = PBXBuildFile; fileRef = {product}; settings = {{ ATTRIBUTES = (CodeSignOnCopy,); }};')
    embed_phase = add(name+"embed", f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; files = ({file}); name = "Embed Core Worker"; dstSubfolderSpec = 6; dstPath = ""; runOnlyForDeploymentPostprocessing = 0;')
    return [embed_phase], dependency


def tun_daemon(add, refs, products, targets):
    name = "VeluneTunDaemon"
    source = "Apple/TunDaemon/main.swift"
    monitor_source = "Apple/TunDaemon/TunNetworkMonitor.swift"
    config = "Config/dev.velune.tun.plist"
    entitlements = "Config/VeluneTunDaemon.entitlements"
    refs.append(add(source, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{source}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(monitor_source, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{monitor_source}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(config, f'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "{config}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(entitlements, f'isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = "{entitlements}"; sourceTree = SOURCE_ROOT;'))
    product = add(name+"product", f'isa = PBXFileReference; explicitFileType = "compiled.mach-o.executable"; path = {name}; sourceTree = BUILT_PRODUCTS_DIR;')
    products.append(product)
    builds = [add(name+path, f'isa = PBXBuildFile; fileRef = {uid(path)};') for path in [source, monitor_source, "Apple/Host/MacTunIPC.swift", "Apple/Host/MacProxyIPC.swift"]]
    phase = add(name+"sources", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(builds)}); runOnlyForDeploymentPostprocessing = 0;')
    settings = 'SDKROOT = macosx; ARCHS = arm64; MACOSX_DEPLOYMENT_TARGET = 26.0; SWIFT_VERSION = 6.0; SWIFT_STRICT_CONCURRENCY = complete; PRODUCT_NAME = VeluneTunDaemon; PRODUCT_BUNDLE_IDENTIFIER = dev.velune.tun; DEVELOPMENT_TEAM = B6AA23TY3H; CODE_SIGN_STYLE = Automatic; CODE_SIGN_IDENTITY = "Apple Development"; CODE_SIGN_ENTITLEMENTS = "Config/VeluneTunDaemon.entitlements"; OTHER_CODE_SIGN_FLAGS = "--identifier dev.velune.tun"; SWIFT_OBJC_BRIDGING_HEADER = "$(SRCROOT)/Prototypes/Apple/Bridge.h"; OTHER_LDFLAGS = "$(inherited) $(SRCROOT)/artifacts/core/macos/libVeluneCore.dylib -lresolv -framework Security -framework CoreFoundation -framework IOKit -framework Network"; LD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks"; SKIP_INSTALL = YES; ENABLE_HARDENED_RUNTIME = YES;'
    configs = [add(name+mode, f'isa = XCBuildConfiguration; buildSettings = {{ {settings} }}; name = {mode};') for mode in ("Debug", "Release")]
    config_list = add(name+"configs", f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
    target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({phase}); buildRules = (); dependencies = (); name = {name}; productName = {name}; productReference = {product}; productType = "com.apple.product-type.tool";')
    targets.append(target)
    dependency = add(name+"dependency", f'isa = PBXTargetDependency; target = {target};')
    phases = []
    for ref, folder, dest in [(product, 6, ""), (uid(config), 1, "Contents/Library/LaunchDaemons")]:
        settings_clause = ' settings = { ATTRIBUTES = (CodeSignOnCopy,); };' if folder == 6 else ''
        file = add(name+"copy"+ref, f'isa = PBXBuildFile; fileRef = {ref};{settings_clause}')
        phases.append(add(name+"embed"+ref, f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; files = ({file}); name = "Embed TUN Daemon {folder}"; dstSubfolderSpec = {folder}; dstPath = "{dest}"; runOnlyForDeploymentPostprocessing = 0;'))
    return phases, dependency


def ios_widget(add, refs, products, targets, asset_ref):
    name = "Velune-iOS-Widget"
    plist = "Config/Widget-iOS.plist"
    entitlements = "Config/Widget-iOS.entitlements"
    sim_entitlements = "Config/Widget-Simulator.entitlements"
    refs.append(add(plist, f'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "{plist}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(entitlements, f'isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = "{entitlements}"; sourceTree = SOURCE_ROOT;'))
    refs.append(add(sim_entitlements, f'isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = "{sim_entitlements}"; sourceTree = SOURCE_ROOT;'))
    product = add(name+"product", f'isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; path = "{name}.appex"; sourceTree = BUILT_PRODUCTS_DIR;')
    products.append(product)
    builds = [add(name+path, f'isa = PBXBuildFile; fileRef = {uid(path)};') for path in WIDGET_SOURCES]
    source_phase = add(name+"sources", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(builds)}); runOnlyForDeploymentPostprocessing = 0;')
    asset_build = add(name+"assetsBuild", f'isa = PBXBuildFile; fileRef = {asset_ref};')
    resource_phase = add(name+"resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({asset_build}); runOnlyForDeploymentPostprocessing = 0;')
    base_settings = (
        'SDKROOT = iphoneos; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"; ARCHS = arm64; '
        'IPHONEOS_DEPLOYMENT_TARGET = 26.0; SWIFT_VERSION = 6.0; SWIFT_STRICT_CONCURRENCY = complete; '
        'PRODUCT_NAME = "Velune-iOS-Widget"; PRODUCT_BUNDLE_IDENTIFIER = dev.velune.widget; '
        'DEVELOPMENT_TEAM = B6AA23TY3H; CODE_SIGN_STYLE = Automatic; CODE_SIGN_IDENTITY = "Apple Development"; '
        'APPLICATION_EXTENSION_API_ONLY = YES; SKIP_INSTALL = YES; GENERATE_INFOPLIST_FILE = NO; '
        'MARKETING_VERSION = 0.1.0; CURRENT_PROJECT_VERSION = 1; '
        'INFOPLIST_FILE = "Config/Widget-iOS.plist"; '
        'CODE_SIGN_ENTITLEMENTS = "Config/Widget-iOS.entitlements"; '
        '"CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*]" = "Config/Widget-Simulator.entitlements"; '
        'TARGETED_DEVICE_FAMILY = 1; SUPPORTS_MACCATALYST = NO; SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD = NO; '
        'ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = VeluneAccent;'
    )
    configs = []
    for mode in ("Debug", "Release"):
        extra = ' SWIFT_OPTIMIZATION_LEVEL = "-Onone";' if mode == "Debug" else ""
        configs.append(add(name+mode, f'isa = XCBuildConfiguration; buildSettings = {{ {base_settings}{extra} }}; name = {mode};'))
    config_list = add(name+"configs", f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
    target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({source_phase},{resource_phase}); buildRules = (); dependencies = (); name = "{name}"; productName = "{name}"; productReference = {product}; productType = "com.apple.product-type.app-extension";')
    targets.append(target)
    dependency = add(name+"dependency", f'isa = PBXTargetDependency; target = {target};')
    copy_file = add(name+"embedFile", f'isa = PBXBuildFile; fileRef = {product}; settings = {{ ATTRIBUTES = (RemoveHeadersOnCopy, CodeSignOnCopy); }};')
    embed_phase = add(name+"embed", f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; files = ({copy_file}); name = "Embed Widget Extension"; dstSubfolderSpec = 13; dstPath = ""; runOnlyForDeploymentPostprocessing = 0;')
    return embed_phase, dependency


def generate():
    objects = []
    def add(name, body):
        objects.append(f"{uid(name)} = {{ {body} }};")
        return uid(name)

    all_sources = sorted(set(APP_SOURCES + HOST_SOURCES + TUNNEL_SOURCES + WIDGET_SOURCES + ["Apple/MacTunnel/main.swift"]))
    refs = [
        add(path, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{path}"; sourceTree = SOURCE_ROOT;')
        for path in all_sources
    ]
    asset_path = "Apple/Resources/Assets.xcassets"
    asset_ref = add(asset_path, f'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = "{asset_path}"; sourceTree = SOURCE_ROOT;')
    refs.append(asset_ref)
    icon_path = "Apple/Resources/Velune.icon"
    icon_ref = add(icon_path, f'isa = PBXFileReference; lastKnownFileType = folder.iconcomposer.icon; path = "{icon_path}"; sourceTree = SOURCE_ROOT;')
    refs.append(icon_ref)
    fixture_path = "Tests/VeluneConfigurationTests/Fixtures/backup-v1-vector.json"
    fixture_ref = add(fixture_path, f'isa = PBXFileReference; lastKnownFileType = text.json; path = "{fixture_path}"; sourceTree = SOURCE_ROOT;')
    refs.append(fixture_ref)
    config_ref = add("xcconfig", 'isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Config/Prototype.xcconfig; sourceTree = SOURCE_ROOT;')
    core_dylib_path = "artifacts/core/macos/libVeluneCore.dylib"
    core_dylib_ref = add(core_dylib_path, f'isa = PBXFileReference; lastKnownFileType = "compiled.mach-o.dylib"; path = "{core_dylib_path}"; sourceTree = SOURCE_ROOT;')
    refs.append(core_dylib_ref)
    specs = [
        ("Velune-iOS-Probe", "iphoneos", "ios", "app", APP_SOURCES),
        ("Velune-Mac-Probe", "macosx", "macos", "app", APP_SOURCES),
        ("Velune-iOS-Tunnel", "iphoneos", "ios", "appex", TUNNEL_SOURCES),
        ("Velune-iOS", "iphoneos", "ios", "app", HOST_SOURCES),
        ("Velune-Mac", "macosx", "macos", "app", HOST_SOURCES),
    ]
    products, targets, schemes = [], [], []
    for name, sdk, platform, kind, sources in specs:
        build_files = [add(name+path, f"isa = PBXBuildFile; fileRef = {uid(path)};") for path in sources]
        phase = add(name+"sources", "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("+",".join(build_files)+"); runOnlyForDeploymentPostprocessing = 0;")
        product_types = {
            "app": ("wrapper.application", "com.apple.product-type.application"),
            "appex": ("wrapper.app-extension", "com.apple.product-type.app-extension"),
            "systemextension": ("wrapper.system-extension", "com.apple.product-type.system-extension"),
        }
        file_type, product_type = product_types[kind]
        suffix = "app" if kind == "app" else kind
        host = name in ["Velune-iOS", "Velune-Mac"]
        product_name = "Velune" if host else "dev.velune.tunnel" if kind == "systemextension" else name
        product_path = f"{product_name}.{suffix}"
        product = add(name+"product", f'isa = PBXFileReference; explicitFileType = "{file_type}"; path = "{product_path}"; sourceTree = BUILT_PRODUCTS_DIR;')
        products.append(product)
        configs = []
        for mode in ["Debug", "Release"]:
            settings = f'SDKROOT = {sdk}; CORE_PLATFORM = {platform}; PRODUCT_NAME = "$(TARGET_NAME)";'
            if sdk == "iphoneos":
                settings += ' "CORE_PLATFORM[sdk=iphonesimulator*]" = "ios-simulator"; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";'
            if kind != "app":
                config_platform = "iOS" if platform == "ios" else "macOS"
                settings += f' PRODUCT_BUNDLE_IDENTIFIER = dev.velune.tunnel; APPLICATION_EXTENSION_API_ONLY = YES; SKIP_INSTALL = YES; GENERATE_INFOPLIST_FILE = NO; MARKETING_VERSION = 0.1.0; CURRENT_PROJECT_VERSION = 1; INFOPLIST_FILE = "Config/PacketTunnel-{config_platform}.plist"; CODE_SIGN_ENTITLEMENTS = "Config/PacketTunnel-{config_platform}.entitlements";'
                if kind == "systemextension":
                    settings += ' MACH_O_TYPE = mh_execute;'
            if host:
                config_platform = "iOS" if platform == "ios" else "macOS"
                settings += f' ASSETCATALOG_COMPILER_APPICON_NAME = Velune; PRODUCT_NAME = Velune; PRODUCT_BUNDLE_IDENTIFIER = dev.velune; INFOPLIST_KEY_CFBundleDisplayName = Velune; MARKETING_VERSION = 0.1.0; CURRENT_PROJECT_VERSION = 1;'
                entitlement_setting = "VELUNE_IOS_HOST_ENTITLEMENTS" if platform == "ios" else "VELUNE_MAC_HOST_ENTITLEMENTS"
                settings += f' CODE_SIGN_ENTITLEMENTS = "$({entitlement_setting})";'
                if platform == "macos":
                    settings += ' INFOPLIST_FILE = "$(VELUNE_MAC_HOST_INFO)"; ENABLE_HARDENED_RUNTIME = YES; LD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks";'
                if platform == "ios":
                    settings += ' INFOPLIST_FILE = "$(VELUNE_IOS_HOST_INFO)"; "CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*]" = "Config/Velune-Simulator.entitlements"; TARGETED_DEVICE_FAMILY = 1; SUPPORTS_MACCATALYST = NO; SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD = NO;'
            if kind == "systemextension":
                settings += ' PRODUCT_NAME = dev.velune.tunnel;'
            if mode == "Debug":
                settings += ' SWIFT_OPTIMIZATION_LEVEL = "-Onone"; SWIFT_ACTIVE_COMPILATION_CONDITIONS = "$(inherited) DEBUG $(VELUNE_CLOUD_SYNC_CONDITION)";'
            else:
                settings += ' SWIFT_ACTIVE_COMPILATION_CONDITIONS = "$(inherited) $(VELUNE_CLOUD_SYNC_CONDITION)";'
            configs.append(add(name+mode, f'isa = XCBuildConfiguration; baseConfigurationReference = {config_ref}; buildSettings = {{ {settings} }}; name = {mode};'))
        config_list = add(name+"configs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
        phases, dependencies, package_deps = [phase], [], []
        if sdk == "macosx" and kind == "app":
            dylib_copy_file = add(name+"embedCoreDylibFile", f'isa = PBXBuildFile; fileRef = {core_dylib_ref}; settings = {{ ATTRIBUTES = (CodeSignOnCopy,); }};')
            phases.append(add(name+"embedCoreDylib", f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; files = ({dylib_copy_file}); name = "Embed VeluneCore Dylib"; dstSubfolderSpec = 10; dstPath = ""; runOnlyForDeploymentPostprocessing = 0;'))
        if name.endswith("-Probe"):
            fixture_build = add(name+"backupFixture", f'isa = PBXBuildFile; fileRef = {fixture_ref};')
            phases.append(add(name+"fixtureResources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({fixture_build}); runOnlyForDeploymentPostprocessing = 0;'))
        if host:
            icon_build = add(name+"iconBuild", f'isa = PBXBuildFile; fileRef = {icon_ref};')
            asset_build = add(name+"assetsBuild", f'isa = PBXBuildFile; fileRef = {asset_ref};')
            phases.append(add(name+"resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({asset_build},{icon_build}); runOnlyForDeploymentPostprocessing = 0;'))
            if platform == "macos":
                sparkle_build = add(name+"sparkleFramework", f'isa = PBXBuildFile; productRef = {uid("sparkleProductDep")};')
                phases.append(add(name+"frameworks", f'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({sparkle_build}); runOnlyForDeploymentPostprocessing = 0;'))
                package_deps.append(uid("sparkleProductDep"))
                extra, dependency = proxy_agent(add, refs, products, targets)
                phases.extend(extra)
                dependencies.append(dependency)
                worker_phases, worker_dep = core_worker(add, refs, products, targets)
                phases.extend(worker_phases)
                dependencies.append(worker_dep)
                daemon_phases, daemon_dep = tun_daemon(add, refs, products, targets)
                phases.extend(daemon_phases)
                dependencies.append(daemon_dep)
            if platform == "ios":
                extension = "Velune-iOS-Tunnel"
                copy_file = add(name+"embedFile", f'isa = PBXBuildFile; fileRef = {uid(extension+"product")}; settings = {{ ATTRIBUTES = (RemoveHeadersOnCopy, CodeSignOnCopy); }};')
                widget_phase, widget_dependency = ios_widget(add, refs, products, targets, asset_ref)
                phases.append(widget_phase)
                dependencies.append(widget_dependency)
                phases.append(add(name+"embed", f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; files = ({copy_file}); name = "Embed Tunnel Extension"; dstSubfolderSpec = 13; dstPath = ""; runOnlyForDeploymentPostprocessing = 0;'))
                dependencies.append(add(name+"dependency", f'isa = PBXTargetDependency; target = {uid(extension)};'))
            geo_files = ["GeoIP.dat", "GeoIP.dat.sha256", "GeoSite.dat", "GeoSite.dat.sha256", "Country.mmdb", "Country.mmdb.sha256", "ASN.mmdb", "ASN.mmdb.sha256"]
            geo_inputs = [f'"$(SRCROOT)/artifacts/geo-baseline/{f}"' for f in geo_files if (ROOT / "artifacts" / "geo-baseline" / f).is_file()]
            geo_outputs = [f'"$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/GeoBaseline/{f}"' for f in geo_files if (ROOT / "artifacts" / "geo-baseline" / f).is_file()]
            geo_script = (
                'set -e\\n'
                'SRC=\\"${SRCROOT}/artifacts/geo-baseline\\"\\n'
                'DST=\\"${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/GeoBaseline\\"\\n'
                'if [ -d \\"$SRC\\" ]; then\\n'
                '  mkdir -p \\"$DST\\"\\n'
                '  for f in GeoIP.dat GeoSite.dat Country.mmdb ASN.mmdb; do\\n'
                '    if [ -f \\"$SRC/$f\\" ] && [ -f \\"$SRC/$f.sha256\\" ]; then\\n'
                '      cp -f \\"$SRC/$f\\" \\"$DST/$f\\"\\n'
                '      cp -f \\"$SRC/$f.sha256\\" \\"$DST/$f.sha256\\"\\n'
                '    fi\\n'
                '  done\\n'
                'fi\\n'
            )
            phases.append(add(
                name+"embedGeoBaseline",
                f'isa = PBXShellScriptBuildPhase; alwaysOutOfDate = 0; buildActionMask = 2147483647; files = (); inputPaths = ({",".join(geo_inputs)}); name = "Embed GeoBaseline"; outputPaths = ({",".join(geo_outputs)}); runOnlyForDeploymentPostprocessing = 0; shellPath = /bin/sh; shellScript = "{geo_script}";'
            ))
        pkg_dep_clause = f' packageProductDependencies = ({",".join(package_deps)});' if package_deps else ''
        target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({",".join(phases)}); buildRules = (); dependencies = ({",".join(dependencies)}); name = "{name}";{pkg_dep_clause} productName = "{name}"; productReference = {product}; productType = "{product_type}";')
        targets.append(target)
        schemes.append((name, target, product_path))
    ui_name = "Velune-iOS-UITests"
    ui_builds = []
    for file in sorted((ROOT/"Tests/VeluneAppUITests").glob("*.swift")):
        ui_source = str(file.relative_to(ROOT))
        ui_ref = add(ui_source, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{ui_source}"; sourceTree = SOURCE_ROOT;')
        refs.append(ui_ref)
        ui_builds.append(add(ui_name+ui_source, f'isa = PBXBuildFile; fileRef = {ui_ref};'))
    ui_phase = add(ui_name+"sources", f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(ui_builds)}); runOnlyForDeploymentPostprocessing = 0;')
    ui_fixture = add(ui_name+"backupFixture", f'isa = PBXBuildFile; fileRef = {fixture_ref};')
    ui_resources = add(ui_name+"resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({ui_fixture}); runOnlyForDeploymentPostprocessing = 0;')
    ui_product = add(ui_name+"product", f'isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = "{ui_name}.xctest"; sourceTree = BUILT_PRODUCTS_DIR;')
    products.append(ui_product)
    ui_configs = []
    for mode in ["Debug", "Release"]:
        settings = 'SDKROOT = iphoneos; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"; ARCHS = arm64; SWIFT_VERSION = 6.0; SWIFT_STRICT_CONCURRENCY = complete; IPHONEOS_DEPLOYMENT_TARGET = 26.0; PRODUCT_NAME = "$(TARGET_NAME)"; PRODUCT_BUNDLE_IDENTIFIER = dev.velune.uitests; GENERATE_INFOPLIST_FILE = YES; DEVELOPMENT_TEAM = B6AA23TY3H; CODE_SIGN_STYLE = Automatic; TEST_TARGET_NAME = "Velune-iOS"; TARGETED_DEVICE_FAMILY = 1;'
        ui_configs.append(add(ui_name+mode, f'isa = XCBuildConfiguration; buildSettings = {{ {settings} }}; name = {mode};'))
    ui_list = add(ui_name+"configs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(ui_configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
    ui_dependency = add(ui_name+"dependency", f'isa = PBXTargetDependency; target = {uid("Velune-iOS")};')
    ui_target = add(ui_name, f'isa = PBXNativeTarget; buildConfigurationList = {ui_list}; buildPhases = ({ui_phase},{ui_resources}); buildRules = (); dependencies = ({ui_dependency}); name = "{ui_name}"; productName = "{ui_name}"; productReference = {ui_product}; productType = "com.apple.product-type.bundle.ui-testing";')
    targets.append(ui_target)
    product_group = add("products", 'isa = PBXGroup; children = ('+",".join(products)+'); name = Products; sourceTree = "<group>";')
    group = add("mainGroup", 'isa = PBXGroup; children = ('+",".join(refs+[config_ref, product_group])+'); sourceTree = "<group>";')
    project_configs = [
        add("project"+mode, f'isa = XCBuildConfiguration; buildSettings = {{ CLANG_ENABLE_MODULES = YES; }}; name = {mode};')
        for mode in ["Debug", "Release"]
    ]
    project_list = add("projectConfigs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(project_configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
    sparkle_pkg = add("sparklePackageRef", 'isa = XCRemoteSwiftPackageReference; repositoryURL = "https://github.com/sparkle-project/Sparkle"; requirement = { kind = upToNextMajorVersion; minimumVersion = 2.9.2; };')
    add("sparkleProductDep", f'isa = XCSwiftPackageProductDependency; package = {sparkle_pkg}; productName = Sparkle;')
    project = add("project", f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2720; }}; buildConfigurationList = {project_list}; compatibilityVersion = "Xcode 16.0"; developmentRegion = en; knownRegions = (en, "zh-Hans", Base); mainGroup = {group}; packageReferences = ({sparkle_pkg}); productRefGroup = {product_group}; projectDirPath = ""; projectRoot = ""; targets = ('+",".join(targets)+");")
    directory = ROOT/"VelunePrototype.xcodeproj"
    directory.mkdir(exist_ok=True)
    (directory/"project.pbxproj").write_text("// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 77; objects = {\n"+"\n".join(objects)+f"\n}}; rootObject = {project}; }}\n")
    scheme_dir = directory/"xcshareddata/xcschemes"
    scheme_dir.mkdir(parents=True, exist_ok=True)
    for name, target, product_path in schemes:
        ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="{product_path}" BlueprintName="{name}" ReferencedContainer="container:VelunePrototype.xcodeproj"/>'
        test_action = ""
        if name == "Velune-iOS":
            test_ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ui_target}" BuildableName="{ui_name}.xctest" BlueprintName="{ui_name}" ReferencedContainer="container:VelunePrototype.xcodeproj"/>'
            test_action = f'<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables><TestableReference skipped="NO">{test_ref}</TestableReference></Testables></TestAction>'
        (scheme_dir/f"{name}.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2720" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ref}</BuildActionEntry></BuildActionEntries></BuildAction>
{test_action}\n<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')

if __name__ == "__main__":
    generate()
