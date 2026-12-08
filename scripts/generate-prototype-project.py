#!/usr/bin/env python3
"""生成 P1 App 与 Packet Tunnel 工程，无外部生成器依赖。"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]
APP_SOURCES = [
    "Prototypes/Apple/VelunePrototypeApp.swift", "Prototypes/Apple/CloudProbe.swift", "Prototypes/Apple/RuntimeProbe.swift", "Prototypes/Apple/LibraryProbe.swift", "Prototypes/Apple/KeychainProbe.swift", "Prototypes/Apple/ResourceProbe.swift",
    "Sources/VeluneSync/EncryptedProfile.swift", "Sources/VeluneSync/RevisionDecision.swift",
    "Apple/Shared/PacketRuntime.swift", "Apple/Shared/CoreProfileValidator.swift", "Apple/Shared/CoreConfigurationPreparer.swift",
] + [str(path.relative_to(ROOT)) for path in sorted((ROOT/"Sources/VeluneConfiguration").glob("*.swift"))]
TUNNEL_SOURCES = ["Apple/Shared/PacketRuntime.swift", "Sources/VeluneConfiguration/RuntimeSnapshot.swift", "Sources/VeluneConfiguration/SnapshotResources.swift"] + [
    str(path.relative_to(ROOT)) for path in sorted((ROOT/"Apple/PacketTunnel").glob("*.swift"))
]


def uid(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()


def generate():
    objects = []
    def add(name, body):
        objects.append(f"{uid(name)} = {{ {body} }};")
        return uid(name)

    all_sources = sorted(set(APP_SOURCES + TUNNEL_SOURCES + ["Apple/MacTunnel/main.swift"]))
    refs = [
        add(path, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{path}"; sourceTree = SOURCE_ROOT;')
        for path in all_sources
    ]
    config_ref = add("xcconfig", 'isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Config/Prototype.xcconfig; sourceTree = SOURCE_ROOT;')
    specs = [
        ("Velune-iOS-Probe", "iphoneos", "ios", "app", APP_SOURCES),
        ("Velune-Mac-Probe", "macosx", "macos", "app", APP_SOURCES),
        ("Velune-iOS-Tunnel", "iphoneos", "ios", "appex", TUNNEL_SOURCES),
        ("Velune-Mac-Tunnel", "macosx", "macos", "systemextension", TUNNEL_SOURCES + ["Apple/MacTunnel/main.swift"]),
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
        product = add(name+"product", f'isa = PBXFileReference; explicitFileType = "{file_type}"; path = "{name}.{suffix}"; sourceTree = BUILT_PRODUCTS_DIR;')
        products.append(product)
        configs = []
        for mode in ["Debug", "Release"]:
            settings = f'SDKROOT = {sdk}; CORE_PLATFORM = {platform}; PRODUCT_NAME = "$(TARGET_NAME)";'
            if sdk == "iphoneos":
                settings += ' "CORE_PLATFORM[sdk=iphonesimulator*]" = "ios-simulator"; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";'
            if kind != "app":
                config_platform = "iOS" if platform == "ios" else "macOS"
                settings += f' PRODUCT_BUNDLE_IDENTIFIER = dev.velune.prototype.tunnel; APPLICATION_EXTENSION_API_ONLY = YES; SKIP_INSTALL = YES; GENERATE_INFOPLIST_FILE = NO; INFOPLIST_FILE = "Config/PacketTunnel-{config_platform}.plist"; CODE_SIGN_ENTITLEMENTS = "Config/PacketTunnel-{config_platform}.entitlements";'
                if kind == "systemextension":
                    settings += ' MACH_O_TYPE = mh_execute;'
            if mode == "Debug":
                settings += ' SWIFT_OPTIMIZATION_LEVEL = "-Onone";'
            configs.append(add(name+mode, f'isa = XCBuildConfiguration; baseConfigurationReference = {config_ref}; buildSettings = {{ {settings} }}; name = {mode};'))
        config_list = add(name+"configs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
        target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({phase}); buildRules = (); dependencies = (); name = "{name}"; productName = "{name}"; productReference = {product}; productType = "{product_type}";')
        targets.append(target)
        schemes.append((name, target, suffix))
    product_group = add("products", 'isa = PBXGroup; children = ('+",".join(products)+'); name = Products; sourceTree = "<group>";')
    group = add("mainGroup", 'isa = PBXGroup; children = ('+",".join(refs+[config_ref, product_group])+'); sourceTree = "<group>";')
    project_configs = [
        add("project"+mode, f'isa = XCBuildConfiguration; buildSettings = {{ CLANG_ENABLE_MODULES = YES; }}; name = {mode};')
        for mode in ["Debug", "Release"]
    ]
    project_list = add("projectConfigs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(project_configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
    project = add("project", f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2720; }}; buildConfigurationList = {project_list}; compatibilityVersion = "Xcode 16.0"; developmentRegion = en; knownRegions = (en, "zh-Hans", Base); mainGroup = {group}; productRefGroup = {product_group}; projectDirPath = ""; projectRoot = ""; targets = ('+",".join(targets)+");")
    directory = ROOT/"VelunePrototype.xcodeproj"
    directory.mkdir(exist_ok=True)
    (directory/"project.pbxproj").write_text("// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 77; objects = {\n"+"\n".join(objects)+f"\n}}; rootObject = {project}; }}\n")
    scheme_dir = directory/"xcshareddata/xcschemes"
    scheme_dir.mkdir(parents=True, exist_ok=True)
    for name, target, suffix in schemes:
        ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="{name}.{suffix}" BlueprintName="{name}" ReferencedContainer="container:VelunePrototype.xcodeproj"/>'
        (scheme_dir/f"{name}.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2720" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ref}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')

if __name__ == "__main__":
    generate()
