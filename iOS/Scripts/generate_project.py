#!/usr/bin/env python3
"""Generate the checked-in iOS project using only Python's standard library.

The macOS Make build is independent. Run this after adding iOS source files;
--check verifies the committed project without rewriting it.
"""
import argparse
import hashlib
import json
import plistlib
import re
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
objects = {}

# Provisioning happens before entitlement-file build-variable expansion. Keep
# the group literal, matching the Info.plist build setting used at runtime.
groups = plistlib.loads((ROOT / "FreeFlow.entitlements").read_bytes())["com.apple.security.application-groups"]
group_setting = re.search(r"^FREEFLOW_APP_GROUP\s*=\s*(\S+)\s*$", (ROOT / "Configuration.xcconfig").read_text(), re.M)
if len(groups) != 1 or not group_setting or groups[0] != group_setting.group(1) or "$" in groups[0] or not groups[0].startswith("group."):
    sys.exit("Use the same literal App Group in FreeFlow.entitlements and Configuration.xcconfig")


def ident(label):
    return hashlib.sha256(label.encode()).hexdigest()[:24].upper()


def obj(label, isa, **fields):
    key = ident(label)
    objects[key] = dict(isa=isa, **fields)
    return key


def encode(value, depth=0):
    if isinstance(value, dict):
        return "{\n" + "".join("\t" * (depth + 1) + json.dumps(k) + " = " + encode(v, depth + 1) + ";\n" for k, v in value.items()) + "\t" * depth + "}"
    if isinstance(value, list):
        return "(" + ", ".join(encode(v, depth) for v in value) + ")"
    return json.dumps(str(value))


files = {}


def file(path):
    if path not in files:
        suffix = Path(path).suffix
        kind = {".swift": "sourcecode.swift", ".json": "text.json", ".html": "text.html", ".xcconfig": "text.xcconfig", ".xcprivacy": "text.xml"}.get(suffix, "text")
        files[path] = obj("file:" + path, "PBXFileReference", lastKnownFileType=kind, path=path, sourceTree="<group>")
    return files[path]


def paths(pattern):
    return sorted(str(p.relative_to(ROOT)) for p in ROOT.glob(pattern))


config_file = file("Configuration.xcconfig")
package = obj("local-package", "XCLocalSwiftPackageReference", relativePath="..")
targets = []
products = []
target_ids = {name: ident("target:" + name) for name in ["FreeFlowIOS", "FreeFlowKeyboard", "FreeFlowIOSTests"]}


def configurations(label, settings):
    configs = []
    for name in ["Debug", "Release"]:
        values = dict(settings)
        if name == "Debug":
            values.update(SWIFT_OPTIMIZATION_LEVEL="-Onone", GCC_OPTIMIZATION_LEVEL="0", ENABLE_TESTABILITY="YES", SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG", ONLY_ACTIVE_ARCH="YES")
        else:
            values.update(SWIFT_OPTIMIZATION_LEVEL="-O", SWIFT_COMPILATION_MODE="wholemodule", DEBUG_INFORMATION_FORMAT="dwarf-with-dsym", ONLY_ACTIVE_ARCH="NO")
        configs.append(obj(label + ":" + name, "XCBuildConfiguration", baseConfigurationReference=config_file, buildSettings=values, name=name))
    return obj(label + ":list", "XCConfigurationList", buildConfigurations=configs, defaultConfigurationIsVisible="0", defaultConfigurationName="Release")


def dependency(owner, target):
    proxy = obj(owner + ":proxy:" + target, "PBXContainerItemProxy", containerPortal=ident("project"), proxyType="1", remoteGlobalIDString=target_ids[target], remoteInfo=target)
    return obj(owner + ":depends:" + target, "PBXTargetDependency", target=target_ids[target], targetProxy=proxy)


def target(name, sources, resources, suffix, product_type, settings, linked=False, depends=None):
    product = obj("product:" + name, "PBXFileReference", explicitFileType={"app": "wrapper.application", "appex": "wrapper.app-extension", "xctest": "wrapper.cfbundle"}[suffix], includeInIndex="0", path=name + "." + suffix, sourceTree="BUILT_PRODUCTS_DIR")
    products.append(product)
    phases = []
    for kind, entries in [("Sources", sources), ("Resources", resources)]:
        builds = [obj(name + ":" + kind + ":" + p, "PBXBuildFile", fileRef=file(p)) for p in entries]
        phases.append(obj(name + ":phase:" + kind, "PBX" + kind + "BuildPhase", buildActionMask="2147483647", files=builds, runOnlyForDeploymentPostprocessing="0"))
    frameworks, packages = [], []
    if linked:
        dep = obj(name + ":LocalASR", "XCSwiftPackageProductDependency", package=package, productName="LocalASR")
        packages.append(dep)
        frameworks.append(obj(name + ":link:LocalASR", "PBXBuildFile", productRef=dep))
    phases.append(obj(name + ":frameworks", "PBXFrameworksBuildPhase", buildActionMask="2147483647", files=frameworks, runOnlyForDeploymentPostprocessing="0"))
    if name == "FreeFlowIOS":
        embed = obj("embed-keyboard", "PBXBuildFile", fileRef=ident("product:FreeFlowKeyboard"), settings={"ATTRIBUTES": ["RemoveHeadersOnCopy"]})
        phases.append(obj("embed-phase", "PBXCopyFilesBuildPhase", buildActionMask="2147483647", dstPath="", dstSubfolderSpec="13", files=[embed], name="Embed App Extensions", runOnlyForDeploymentPostprocessing="0"))
    config = configurations(name, dict(PRODUCT_NAME=name, SDKROOT="iphoneos", **settings))
    targets.append(obj("target:" + name, "PBXNativeTarget", buildConfigurationList=config, buildPhases=phases, buildRules=[], dependencies=[dependency(name, x) for x in (depends or [])], name=name, packageProductDependencies=packages, productName=name, productReference=product, productType=product_type))


shared = paths("Shared/*.swift")
manifest = paths("Shared/*ModelManifest.json") + ["PrivacyInfo.xcprivacy"] + paths("ThirdPartyNotices/*.txt")
capture_resources = paths("Keyboard/Resources/*")
target("FreeFlowKeyboard", shared + paths("Keyboard/*.swift"), manifest + capture_resources,
       "appex", "com.apple.product-type.app-extension", dict(
           PRODUCT_BUNDLE_IDENTIFIER="$(FREEFLOW_BUNDLE_PREFIX).keyboard", INFOPLIST_FILE="Keyboard/Info.plist",
           CODE_SIGN_ENTITLEMENTS="FreeFlow.entitlements", APPLICATION_EXTENSION_API_ONLY="YES", SKIP_INSTALL="YES",
           LD_RUNPATH_SEARCH_PATHS="$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks"), linked=True)
target("FreeFlowIOS", shared + paths("SetupApp/*.swift"), manifest,
       "app", "com.apple.product-type.application", dict(
           PRODUCT_BUNDLE_IDENTIFIER="$(FREEFLOW_BUNDLE_PREFIX)", INFOPLIST_FILE="SetupApp/Info.plist",
           CODE_SIGN_ENTITLEMENTS="FreeFlow.entitlements", LD_RUNPATH_SEARCH_PATHS="$(inherited) @executable_path/Frameworks"), depends=["FreeFlowKeyboard"])
test_helpers = [p for p in ["Keyboard/TranscriptInsertionGuard.swift", "Keyboard/KeyboardSessionRecovery.swift", "Keyboard/KeyboardRecordingBuffer.swift", "Keyboard/KeyboardInputState.swift", "Keyboard/KeyboardSurfaceView.swift", "Keyboard/WebAudioCapture.swift", "SetupApp/ReduxModelInstaller.swift", "SetupApp/SetupModel.swift"] if (ROOT / p).exists()]
target("FreeFlowIOSTests", shared + test_helpers + paths("Tests/*.swift"), manifest + capture_resources,
       "xctest", "com.apple.product-type.bundle.unit-test", dict(
           PRODUCT_BUNDLE_IDENTIFIER="$(FREEFLOW_BUNDLE_PREFIX).tests", GENERATE_INFOPLIST_FILE="YES",
           TEST_HOST="$(BUILT_PRODUCTS_DIR)/FreeFlowIOS.app/FreeFlowIOS", BUNDLE_LOADER="$(TEST_HOST)",
           LD_RUNPATH_SEARCH_PATHS="$(inherited) @executable_path/Frameworks @loader_path/Frameworks"), linked=True, depends=["FreeFlowIOS"])

product_group = obj("products", "PBXGroup", children=products, name="Products", sourceTree="<group>")
group = obj("group", "PBXGroup", children=list(files.values()) + [product_group], sourceTree="<group>")
project = obj("project", "PBXProject", attributes={
                  "BuildIndependentTargetsInParallel": "YES", "LastUpgradeCheck": "2700",
                  "TargetAttributes": {target_ids[name]: {
                      "SystemCapabilities": {"com.apple.ApplicationGroups.iOS": {"enabled": "1"}}
                  } for name in ["FreeFlowIOS", "FreeFlowKeyboard"]}},
              buildConfigurationList=configurations("project-config", {"ALWAYS_SEARCH_USER_PATHS": "NO", "ENABLE_STRICT_OBJC_MSGSEND": "YES"}),
              compatibilityVersion="Xcode 14.0", developmentRegion="en", hasScannedForEncodings="0", knownRegions=["en", "Base"],
              mainGroup=group, packageReferences=[package], productRefGroup=product_group, projectDirPath="", projectRoot="", targets=targets)
document = dict(archiveVersion="1", classes={}, objectVersion="56", objects=objects, rootObject=project)
content = "// !$*UTF8*$!\n" + encode(document) + "\n"
project_dir = ROOT / "FreeFlowIOS.xcodeproj"
output = project_dir / "project.pbxproj"

scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>
    <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
      <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_ids['FreeFlowIOS']}" BuildableName="FreeFlowIOS.app" BlueprintName="FreeFlowIOS" ReferencedContainer="container:FreeFlowIOS.xcodeproj"/>
    </BuildActionEntry>
  </BuildActionEntries></BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables>
    <TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_ids['FreeFlowIOSTests']}" BuildableName="FreeFlowIOSTests.xctest" BlueprintName="FreeFlowIOSTests" ReferencedContainer="container:FreeFlowIOS.xcodeproj"/></TestableReference>
  </Testables></TestAction>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES">
    <BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_ids['FreeFlowIOS']}" BuildableName="FreeFlowIOS.app" BlueprintName="FreeFlowIOS" ReferencedContainer="container:FreeFlowIOS.xcodeproj"/></BuildableProductRunnable>
  </LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
'''
scheme_path = project_dir / "xcshareddata/xcschemes/FreeFlowIOS.xcscheme"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--check", action="store_true")
args = parser.parse_args()
lock_path = project_dir / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
root_lock = ROOT.parent / "Package.resolved"
if args.check:
    if not output.exists() or output.read_text() != content or not scheme_path.exists() or scheme_path.read_text() != scheme:
        sys.exit("iOS project is stale. Run python3 iOS/Scripts/generate_project.py")
    if not lock_path.exists() or json.loads(lock_path.read_text())["pins"] != json.loads(root_lock.read_text())["pins"]:
        sys.exit("iOS dependency pins differ from the Mac package. Regenerate before resolving.")
    print("iOS project matches its source files.")
else:
    scheme_path.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(content)
    scheme_path.write_text(scheme)
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path.write_text(root_lock.read_text())
    print("Generated iOS/FreeFlowIOS.xcodeproj")
