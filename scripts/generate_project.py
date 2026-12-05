#!/usr/bin/env python3
"""Generate a deterministic Xcode project using Python's standard library only."""
from pathlib import Path
import argparse
import hashlib
import json
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent
objects = {}


def ident(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()


def add(seed, isa, **values):
    key = ident(seed)
    objects[key] = dict(isa=isa, **values)
    return key


def serialize(value, indent=0):
    if isinstance(value, dict):
        return "{\n" + "".join("\t" * (indent + 1) + serialize(k) + " = " + serialize(v, indent + 1) + ";\n" for k, v in value.items()) + "\t" * indent + "}"
    if isinstance(value, list):
        return "(\n" + "".join("\t" * (indent + 1) + serialize(v, indent + 1) + ",\n" for v in value) + "\t" * indent + ")"
    if isinstance(value, int):
        return str(value)
    return json.dumps(str(value), ensure_ascii=False)


def file_reference(path, file_type):
    return add("file:" + path, "PBXFileReference", lastKnownFileType=file_type, path=path, sourceTree="SOURCE_ROOT")


def phase_file(seed, file_id, attributes=None):
    values = dict(fileRef=file_id)
    if attributes:
        values["settings"] = {"ATTRIBUTES": attributes}
    return add("buildfile:" + seed, "PBXBuildFile", **values)


def phase(seed, isa, files, **extra):
    return add("phase:" + seed, isa, buildActionMask=2147483647, files=files, runOnlyForDeploymentPostprocessing=0, **extra)


def configurations(name, common, debug=None, release=None):
    refs = []
    for config, override in [("Debug", debug or {}), ("Release", release or {})]:
        refs.append(add(name + ":" + config, "XCBuildConfiguration", buildSettings={**common, **override}, name=config))
    return add("configs:" + name, "XCConfigurationList", buildConfigurations=refs, defaultConfigurationIsVisible=0, defaultConfigurationName="Release")


def dependency(name, target_id):
    proxy = add("proxy:" + name, "PBXContainerItemProxy", containerPortal=ident("project"), proxyType=1,
                remoteGlobalIDString=target_id, remoteInfo=name)
    return add("dependency:" + name, "PBXTargetDependency", target=target_id, targetProxy=proxy)


def scheme(app_target, tests_target):
    root = ET.Element("Scheme", LastUpgradeVersion="1640", version="1.3")
    build = ET.SubElement(root, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entries = ET.SubElement(build, "BuildActionEntries")
    entry = ET.SubElement(entries, "BuildActionEntry", buildForTesting="YES", buildForRunning="YES", buildForProfiling="YES", buildForArchiving="YES", buildForAnalyzing="YES")
    def reference(parent, target, product, name):
        ET.SubElement(parent, "BuildableReference", BuildableIdentifier="primary", BlueprintIdentifier=target,
                      BuildableName=product, BlueprintName=name, ReferencedContainer="container:PaletteCamera.xcodeproj")
    reference(entry, app_target, "PaletteCamera.app", "PaletteCamera")
    test = ET.SubElement(root, "TestAction", buildConfiguration="Debug", selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB", selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB", shouldUseLaunchSchemeArgsEnv="YES")
    testables = ET.SubElement(test, "Testables")
    testable = ET.SubElement(testables, "TestableReference", skipped="NO")
    reference(testable, tests_target, "PaletteCameraTests.xctest", "PaletteCameraTests")
    launch = ET.SubElement(root, "LaunchAction", buildConfiguration="Debug", selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB", selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB", launchStyle="0", useCustomWorkingDirectory="NO", ignoresPersistentStateOnLaunch="NO", debugDocumentVersioning="YES", debugServiceExtension="internal", allowLocationSimulation="YES")
    runnable = ET.SubElement(launch, "BuildableProductRunnable", runnableDebuggingMode="0")
    reference(runnable, app_target, "PaletteCamera.app", "PaletteCamera")
    profile = ET.SubElement(root, "ProfileAction", buildConfiguration="Release", shouldUseLaunchSchemeArgsEnv="YES", savedToolIdentifier="", useCustomWorkingDirectory="NO", debugDocumentVersioning="YES")
    reference(ET.SubElement(profile, "BuildableProductRunnable", runnableDebuggingMode="0"), app_target, "PaletteCamera.app", "PaletteCamera")
    ET.SubElement(root, "AnalyzeAction", buildConfiguration="Debug")
    ET.SubElement(root, "ArchiveAction", buildConfiguration="Release", revealArchiveInOrganizer="YES")
    ET.indent(root, space="  ")
    return '<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="unicode") + "\n"


def generate():
    app_sources = sorted([*ROOT.glob("PaletteCamera/*.swift"), *ROOT.glob("PaletteCamera/*.m")], key=lambda p: p.as_posix())
    core_sources = sorted(ROOT.glob("Vendor/StylePortCore/Sources/StylePortCore/*.swift"), key=lambda p: p.as_posix())
    test_sources = sorted(ROOT.glob("Tests/*.swift"), key=lambda p: p.as_posix())
    if not app_sources or not core_sources or not test_sources:
        raise RuntimeError("Missing app, framework, or test sources")
    groups = []
    phases = {}
    for name, sources in [("App", app_sources), ("Core", core_sources), ("Tests", test_sources)]:
        refs, builds = [], []
        for path in sources:
            relative = path.relative_to(ROOT).as_posix()
            ref = file_reference(relative, "sourcecode.c.objc" if path.suffix == ".m" else "sourcecode.swift")
            refs.append(ref)
            builds.append(phase_file(name + ":" + relative, ref))
        if name == "App":
            refs.append(file_reference("PaletteCamera/Info.plist", "text.plist.xml"))
            refs.append(file_reference("PaletteCamera/PaletteNativeBridge.h", "sourcecode.c.h"))
        groups.append(add("group:" + name, "PBXGroup", children=refs, name=name, sourceTree="<group>"))
        phases[name] = phase(name + ":sources", "PBXSourcesBuildPhase", builds)
    profiles = file_reference("Vendor/StylePortCore/Resources/Profiles", "folder")
    test_fixtures = file_reference("Tests/Fixtures", "folder")
    objects[ident("group:Tests")]["children"].append(test_fixtures)
    objects[ident("group:Core")]["children"].append(profiles)
    license_ref = file_reference("Vendor/StylePortCore/LICENSE", "text")
    objects[ident("group:Core")]["children"].append(license_ref)
    products = {}
    for name, product, kind in [("App", "PaletteCamera.app", "wrapper.application"), ("Core", "StylePortCore.framework", "wrapper.framework"), ("Tests", "PaletteCameraTests.xctest", "wrapper.cfbundle")]:
        products[name] = add("product:" + name, "PBXFileReference", explicitFileType=kind, includeInIndex=0, path=product, sourceTree="BUILT_PRODUCTS_DIR")
    product_group = add("group:Products", "PBXGroup", children=list(products.values()), name="Products", sourceTree="<group>")
    main = add("group:Main", "PBXGroup", children=groups + [product_group], sourceTree="<group>")
    settings = {
        "IPHONEOS_DEPLOYMENT_TARGET": "17.0", "SDKROOT": "iphoneos", "SWIFT_VERSION": "5.0",
        "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES", "SWIFT_STRICT_CONCURRENCY": "minimal",
        "TARGETED_DEVICE_FAMILY": "1", "CODE_SIGN_STYLE": "Automatic", "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator", "SUPPORTS_MACCATALYST": "NO",
        "FRAMEWORK_SEARCH_PATHS": ["$(inherited)", "$(BUILT_PRODUCTS_DIR)"],
    }
    project_configs = configurations("Project", settings,
        {"DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_TESTABILITY": "YES", "SWIFT_OPTIMIZATION_LEVEL": "-Onone", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG"},
        {"DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "SWIFT_OPTIMIZATION_LEVEL": "-O", "SWIFT_COMPILATION_MODE": "wholemodule"})
    app_configs = configurations("App", {"PRODUCT_BUNDLE_IDENTIFIER": "local.palettecamera.prototype", "PRODUCT_NAME": "PaletteCamera", "INFOPLIST_FILE": "PaletteCamera/Info.plist", "GENERATE_INFOPLIST_FILE": "NO", "SWIFT_OBJC_BRIDGING_HEADER": "PaletteCamera/PaletteNativeBridge.h", "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"], "MARKETING_VERSION": "1.0", "CURRENT_PROJECT_VERSION": "104"})
    core_configs = configurations("Core", {"PRODUCT_BUNDLE_IDENTIFIER": "local.palettecamera.StylePortCore", "PRODUCT_NAME": "StylePortCore", "PRODUCT_MODULE_NAME": "StylePortCore", "GENERATE_INFOPLIST_FILE": "YES", "DEFINES_MODULE": "YES", "SKIP_INSTALL": "YES", "MACH_O_TYPE": "mh_dylib", "INSTALL_PATH": "$(LOCAL_LIBRARY_DIR)/Frameworks", "DYLIB_INSTALL_NAME_BASE": "@rpath", "LD_DYLIB_INSTALL_NAME": "@rpath/$(EXECUTABLE_PATH)"})
    test_configs = configurations("Tests", {"SWIFT_OBJC_BRIDGING_HEADER": "PaletteCamera/PaletteNativeBridge.h", "PRODUCT_BUNDLE_IDENTIFIER": "local.palettecamera.tests", "PRODUCT_NAME": "PaletteCameraTests", "GENERATE_INFOPLIST_FILE": "YES", "TEST_HOST": "$(BUILT_PRODUCTS_DIR)/PaletteCamera.app/PaletteCamera", "BUNDLE_LOADER": "$(TEST_HOST)", "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks"]})
    core_id = add("target:Core", "PBXNativeTarget", buildConfigurationList=core_configs,
        buildPhases=[phases["Core"], phase("Core:frameworks", "PBXFrameworksBuildPhase", []), phase("Core:resources", "PBXResourcesBuildPhase", [phase_file("Core:profiles", profiles)])],
        buildRules=[], dependencies=[], name="StylePortCore", productName="StylePortCore", productReference=products["Core"], productType="com.apple.product-type.framework")
    app_id = add("target:App", "PBXNativeTarget", buildConfigurationList=app_configs,
        buildPhases=[phases["App"], phase("App:frameworks", "PBXFrameworksBuildPhase", [phase_file("App:core-link", products["Core"])]), phase("App:resources", "PBXResourcesBuildPhase", []), phase("App:embed", "PBXCopyFilesBuildPhase", [phase_file("App:core-embed", products["Core"], ["CodeSignOnCopy", "RemoveHeadersOnCopy"])], dstPath="", dstSubfolderSpec=10, name="Embed Frameworks")],
        buildRules=[], dependencies=[dependency("StylePortCore", core_id)], name="PaletteCamera", productName="PaletteCamera", productReference=products["App"], productType="com.apple.product-type.application")
    tests_id = add("target:Tests", "PBXNativeTarget", buildConfigurationList=test_configs,
        buildPhases=[phases["Tests"], phase("Tests:frameworks", "PBXFrameworksBuildPhase", [phase_file("Tests:core-link", products["Core"])]), phase("Tests:resources", "PBXResourcesBuildPhase", [phase_file("Tests:fixtures", test_fixtures)])],
        buildRules=[], dependencies=[dependency("PaletteCamera", app_id)], name="PaletteCameraTests", productName="PaletteCameraTests", productReference=products["Tests"], productType="com.apple.product-type.bundle.unit-test")
    project = add("project", "PBXProject", attributes={"LastUpgradeCheck": "1640", "BuildIndependentTargetsInParallel": "YES", "TargetAttributes": {app_id: {"CreatedOnToolsVersion": "16.4"}, core_id: {"CreatedOnToolsVersion": "16.4"}, tests_id: {"CreatedOnToolsVersion": "16.4", "TestTargetID": app_id}}},
        buildConfigurationList=project_configs, compatibilityVersion="Xcode 14.0", developmentRegion="zh_CN", hasScannedForEncodings=0, knownRegions=["zh_CN", "en", "Base"], mainGroup=main, productRefGroup=product_group,
        projectDirPath="", projectRoot="", targets=[app_id, core_id, tests_id])
    document = {"archiveVersion": 1, "classes": {}, "objectVersion": 56, "objects": objects, "rootObject": project}
    return {
        "PaletteCamera.xcodeproj/project.pbxproj": "// !$*UTF8*$!\n" + serialize(document) + "\n",
        "PaletteCamera.xcodeproj/xcshareddata/xcschemes/PaletteCamera.xcscheme": scheme(app_id, tests_id),
        "PaletteCamera.xcodeproj/project.xcworkspace/contents.xcworkspacedata": '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="self:"/></Workspace>\n',
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Verify committed files match the generator")
    args = parser.parse_args()
    outputs = generate()
    stale = []
    for name, contents in outputs.items():
        path = ROOT / name
        if args.check:
            if not path.exists() or path.read_text(encoding="utf-8") != contents: stale.append(name)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(contents, encoding="utf-8", newline="\n")
    if stale:
        sys.exit("Project needs regeneration: " + ", ".join(stale))
    print("Project verified" if args.check else "Generated PaletteCamera.xcodeproj")
