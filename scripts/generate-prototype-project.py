#!/usr/bin/env python3
"""生成 P1 技术原型工程，无外部生成器依赖。"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]

def uid(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()

def generate():
    objects = []
    def add(name, body):
        objects.append(f"{uid(name)} = {{ {body} }};")
        return uid(name)
    sources = ["Prototypes/Apple/VelunePrototypeApp.swift", "Sources/VeluneSync/EncryptedProfile.swift", "Sources/VeluneSync/RevisionDecision.swift", "Prototypes/Apple/CloudProbe.swift"]
    refs = [add(path, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{path}"; sourceTree = SOURCE_ROOT;') for path in sources]
    config_ref = add("xcconfig", 'isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Config/Prototype.xcconfig; sourceTree = SOURCE_ROOT;')
    products, targets, schemes = [], [], []
    for name, sdk, platform in [("Velune-iOS-Probe", "iphoneos", "ios"), ("Velune-Mac-Probe", "macosx", "macos")]:
        build_files = [add(name+path, f"isa = PBXBuildFile; fileRef = {uid(path)};") for path in sources]
        phase = add(name+"sources", "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("+",".join(build_files)+"); runOnlyForDeploymentPostprocessing = 0;")
        product = add(name+"product", f'isa = PBXFileReference; explicitFileType = wrapper.application; path = "{name}.app"; sourceTree = BUILT_PRODUCTS_DIR;')
        products.append(product)
        configs = []
        for mode in ["Debug", "Release"]:
            settings = f'SDKROOT = {sdk}; CORE_PLATFORM = {platform}; PRODUCT_NAME = "$(TARGET_NAME)";'
            if sdk == "iphoneos":
                settings += ' "CORE_PLATFORM[sdk=iphonesimulator*]" = "ios-simulator"; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";'
            if mode == "Debug":
                settings += ' SWIFT_OPTIMIZATION_LEVEL = "-Onone";'
            configs.append(add(name+mode, f'isa = XCBuildConfiguration; baseConfigurationReference = {config_ref}; buildSettings = {{ {settings} }}; name = {mode};'))
        config_list = add(name+"configs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
        target = add(name, f'isa = PBXNativeTarget; buildConfigurationList = {config_list}; buildPhases = ({phase}); buildRules = (); dependencies = (); name = "{name}"; productName = "{name}"; productReference = {product}; productType = "com.apple.product-type.application";')
        targets.append(target)
        schemes.append((name, target))
    product_group = add("products", 'isa = PBXGroup; children = ('+",".join(products)+'); name = Products; sourceTree = "<group>";')
    group = add("mainGroup", 'isa = PBXGroup; children = ('+",".join(refs+[config_ref, product_group])+'); sourceTree = "<group>";')
    project_configs = [add("project"+mode, f'isa = XCBuildConfiguration; buildSettings = {{ CLANG_ENABLE_MODULES = YES; }}; name = {mode};') for mode in ["Debug", "Release"]]
    project_list = add("projectConfigs", "isa = XCConfigurationList; buildConfigurations = ("+",".join(project_configs)+"); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")
    project = add("project", f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2720; }}; buildConfigurationList = {project_list}; compatibilityVersion = "Xcode 16.0"; developmentRegion = en; knownRegions = (en, "zh-Hans", Base); mainGroup = {group}; productRefGroup = {product_group}; projectDirPath = ""; projectRoot = ""; targets = ('+",".join(targets)+");")
    directory = ROOT/"VelunePrototype.xcodeproj"
    directory.mkdir(exist_ok=True)
    (directory/"project.pbxproj").write_text("// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 77; objects = {\n"+"\n".join(objects)+f"\n}}; rootObject = {project}; }}\n")
    scheme_dir = directory/"xcshareddata/xcschemes"
    scheme_dir.mkdir(parents=True, exist_ok=True)
    for name, target in schemes:
        ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="{name}.app" BlueprintName="{name}" ReferencedContainer="container:VelunePrototype.xcodeproj"/>'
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
