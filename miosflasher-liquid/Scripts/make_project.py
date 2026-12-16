#!/usr/bin/env python3
"""生成 MiosFlasher.xcodeproj/project.pbxproj（不依赖 Xcode / XcodeGen）。

用法：在仓库根目录执行 `python3 Scripts/make_project.py`；
新增 Swift 文件后重新执行即可（会自动扫描 MiosFlasher/ 下的源码与资源）。
"""
import hashlib
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = "MiosFlasher"
BUNDLE_ID = "com.miosflasher.ios"
DEPLOYMENT = "16.0"

SOURCE_DIRS = ["App", "BLE", "Core", "Net", "UI"]
RESOURCE_FILES = [
    ("Resources", "mios-tft_v1.3.0.bin"),
    ("Resources", "Stock_TFT_2.5.15_FullAB_Rollback.bin"),
    ("Resources", "eva_system01.ntm"),
]


def oid(*parts):
    digest = hashlib.sha1("|".join(parts).encode()).hexdigest().upper()
    return digest[:24]


def file_reference(path_in_group, name):
    return oid("ref", path_in_group, name)


def build_file(path_in_group, name):
    return oid("build", path_in_group, name)


def main():
    swift_files = []
    for source_dir in SOURCE_DIRS:
        directory = os.path.join(ROOT, APP, source_dir)
        if not os.path.isdir(directory):
            continue
        for entry in sorted(os.listdir(directory)):
            if entry.endswith(".swift"):
                swift_files.append((source_dir, entry))

    lines = []
    add = lines.append

    add("// !$*UTF8*$!")
    add("{")
    add("\tarchiveVersion = 1;")
    add("\tclasses = {")
    add("\t};")
    add("\tobjectVersion = 56;")
    add("\tobjects = {")
    add("")

    # PBXBuildFile
    add("/* Begin PBXBuildFile section */")
    for group, name in swift_files:
        add(f"\t\t{build_file(group, name)} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {file_reference(group, name)} /* {name} */; }};")
    for group, name in RESOURCE_FILES:
        add(f"\t\t{build_file(group, name)} /* {name} in Resources */ = {{isa = PBXBuildFile; fileRef = {file_reference(group, name)} /* {name} */; }};")
    assets_build = oid("build", "Assets.xcassets")
    add(f"\t\t{assets_build} /* Assets.xcassets in Resources */ = {{isa = PBXBuildFile; fileRef = {oid('ref', 'Assets.xcassets')} /* Assets.xcassets */; }};")
    add("/* End PBXBuildFile section */")
    add("")

    # PBXFileReference
    add("/* Begin PBXFileReference section */")
    app_ref = oid("ref", "product", "MiosFlasher.app")
    add(f"\t\t{app_ref} /* MiosFlasher.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = MiosFlasher.app; sourceTree = BUILT_PRODUCTS_DIR; }};")
    for group, name in swift_files:
        add(f"\t\t{file_reference(group, name)} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = \"<group>\"; }};")
    for group, name in RESOURCE_FILES:
        ext = name.rsplit(".", 1)[-1]
        ftype = "file" if ext in ("bin", "ntm") else "text"
        add(f"\t\t{file_reference(group, name)} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = {name}; sourceTree = \"<group>\"; }};")
    add(f"\t\t{oid('ref', 'Assets.xcassets')} /* Assets.xcassets */ = {{isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = \"<group>\"; }};")
    add(f"\t\t{oid('ref', 'Info.plist')} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};")
    add(f"\t\t{oid('ref', 'MiosFlasher.entitlements')} /* MiosFlasher.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = MiosFlasher.entitlements; sourceTree = \"<group>\"; }};")
    add("/* End PBXFileReference section */")
    add("")

    # PBXFrameworksBuildPhase
    frameworks_phase = oid("phase", "frameworks")
    add("/* Begin PBXFrameworksBuildPhase section */")
    add(f"\t\t{frameworks_phase} /* Frameworks */ = {{")
    add("\t\t\tisa = PBXFrameworksBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXFrameworksBuildPhase section */")
    add("")

    # PBXGroup
    add("/* Begin PBXGroup section */")
    main_group = oid("group", "main")
    app_group = oid("group", "app")
    products_group = oid("group", "products")

    add(f"\t\t{main_group} = {{")
    add("\t\t\tisa = PBXGroup;")
    add("\t\t\tchildren = (")
    add(f"\t\t\t\t{app_group} /* MiosFlasher */,")
    add(f"\t\t\t\t{products_group} /* Products */,")
    add("\t\t\t);")
    add("\t\t\tsourceTree = \"<group>\";")
    add("\t\t};")

    add(f"\t\t{app_group} /* MiosFlasher */ = {{")
    add("\t\t\tisa = PBXGroup;")
    add("\t\t\tchildren = (")
    for source_dir in SOURCE_DIRS:
        add(f"\t\t\t\t{oid('group', source_dir)} /* {source_dir} */,")
    add(f"\t\t\t\t{oid('ref', 'Assets.xcassets')} /* Assets.xcassets */,")
    add(f"\t\t\t\t{oid('group', 'Resources')} /* Resources */,")
    add(f"\t\t\t\t{oid('ref', 'Info.plist')} /* Info.plist */,")
    add(f"\t\t\t\t{oid('ref', 'MiosFlasher.entitlements')} /* MiosFlasher.entitlements */,")
    add("\t\t\t);")
    add(f"\t\t\tpath = {APP};")
    add("\t\t\tsourceTree = \"<group>\";")
    add("\t\t};")

    for source_dir in SOURCE_DIRS:
        add(f"\t\t{oid('group', source_dir)} /* {source_dir} */ = {{")
        add("\t\t\tisa = PBXGroup;")
        add("\t\t\tchildren = (")
        for group, name in swift_files:
            if group == source_dir:
                add(f"\t\t\t\t{file_reference(group, name)} /* {name} */,")
        add("\t\t\t);")
        add(f"\t\t\tpath = {source_dir};")
        add("\t\t\tsourceTree = \"<group>\";")
        add("\t\t};")

    add(f"\t\t{oid('group', 'Resources')} /* Resources */ = {{")
    add("\t\t\tisa = PBXGroup;")
    add("\t\t\tchildren = (")
    for group, name in RESOURCE_FILES:
        add(f"\t\t\t\t{file_reference(group, name)} /* {name} */,")
    add("\t\t\t);")
    add("\t\t\tpath = Resources;")
    add("\t\t\tsourceTree = \"<group>\";")
    add("\t\t};")

    add(f"\t\t{products_group} /* Products */ = {{")
    add("\t\t\tisa = PBXGroup;")
    add("\t\t\tchildren = (")
    add(f"\t\t\t\t{app_ref} /* MiosFlasher.app */,")
    add("\t\t\t);")
    add("\t\t\tname = Products;")
    add("\t\t\tsourceTree = \"<group>\";")
    add("\t\t};")
    add("/* End PBXGroup section */")
    add("")

    # PBXNativeTarget
    target = oid("target", "app")
    sources_phase = oid("phase", "sources")
    resources_phase = oid("phase", "resources")
    add("/* Begin PBXNativeTarget section */")
    add(f"\t\t{target} /* MiosFlasher */ = {{")
    add("\t\t\tisa = PBXNativeTarget;")
    add(f"\t\t\tbuildConfigurationList = {oid('configlist', 'target')} /* Build configuration list for PBXNativeTarget \"MiosFlasher\" */;")
    add("\t\t\tbuildPhases = (")
    add(f"\t\t\t\t{sources_phase} /* Sources */,")
    add(f"\t\t\t\t{frameworks_phase} /* Frameworks */,")
    add(f"\t\t\t\t{resources_phase} /* Resources */,")
    add("\t\t\t);")
    add("\t\t\tbuildRules = (")
    add("\t\t\t);")
    add("\t\t\tdependencies = (")
    add("\t\t\t);")
    add("\t\t\tname = MiosFlasher;")
    add("\t\t\tproductName = MiosFlasher;")
    add(f"\t\t\tproductReference = {app_ref} /* MiosFlasher.app */;")
    add("\t\t\tproductType = \"com.apple.product-type.application\";")
    add("\t\t};")
    add("/* End PBXNativeTarget section */")
    add("")

    # PBXProject
    project = oid("project")
    add("/* Begin PBXProject section */")
    add(f"\t\t{project} /* Project object */ = {{")
    add("\t\t\tisa = PBXProject;")
    add("\t\t\tattributes = {")
    add("\t\t\t\tBuildIndependentTargetsInParallel = 1;")
    add("\t\t\t\tLastSwiftUpdateCheck = 1500;")
    add("\t\t\t\tLastUpgradeCheck = 1500;")
    add("\t\t\t\tTargetAttributes = {")
    add(f"\t\t\t\t\t{target} = {{")
    add("\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;")
    add("\t\t\t\t\t};")
    add("\t\t\t\t};")
    add("\t\t\t};")
    add(f"\t\t\tbuildConfigurationList = {oid('configlist', 'project')} /* Build configuration list for PBXProject \"MiosFlasher\" */;")
    add("\t\t\tcompatibilityVersion = \"Xcode 14.0\";")
    add("\t\t\tdevelopmentRegion = \"zh-Hans\";")
    add("\t\t\thasScannedForEncodings = 0;")
    add("\t\t\tknownRegions = (")
    add("\t\t\t\t\"zh-Hans\",")
    add("\t\t\t\tBase,")
    add("\t\t\t);")
    add(f"\t\t\tmainGroup = {main_group};")
    add(f"\t\t\tproductRefGroup = {products_group} /* Products */;")
    add("\t\t\tprojectDirPath = \"\";")
    add("\t\t\tprojectRoot = \"\";")
    add("\t\t\ttargets = (")
    add(f"\t\t\t\t{target} /* MiosFlasher */,")
    add("\t\t\t);")
    add("\t\t};")
    add("/* End PBXProject section */")
    add("")

    # PBXResourcesBuildPhase
    add("/* Begin PBXResourcesBuildPhase section */")
    add(f"\t\t{resources_phase} /* Resources */ = {{")
    add("\t\t\tisa = PBXResourcesBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    add(f"\t\t\t\t{assets_build} /* Assets.xcassets in Resources */,")
    for group, name in RESOURCE_FILES:
        add(f"\t\t\t\t{build_file(group, name)} /* {name} in Resources */,")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXResourcesBuildPhase section */")
    add("")

    # PBXSourcesBuildPhase
    add("/* Begin PBXSourcesBuildPhase section */")
    add(f"\t\t{sources_phase} /* Sources */ = {{")
    add("\t\t\tisa = PBXSourcesBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    for group, name in swift_files:
        add(f"\t\t\t\t{build_file(group, name)} /* {name} in Sources */,")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXSourcesBuildPhase section */")
    add("")

    common_settings = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "CLANG_ANALYZER_NONNULL": "YES",
        "CLANG_ENABLE_MODULES": "YES",
        "CLANG_ENABLE_OBJC_ARC": "YES",
        "CLANG_WARN_BOOL_CONVERSION": "YES",
        "CLANG_WARN_DOCUMENTATION_COMMENTS": "YES",
        "CLANG_WARN_EMPTY_BODY": "YES",
        "CLANG_WARN_UNREACHABLE_CODE": "YES",
        "COPY_PHASE_STRIP": "NO",
        "DEBUG_INFORMATION_FORMAT": "dwarf",
        "ENABLE_STRICT_OBJC_MSGSEND": "YES",
        "ENABLE_TESTABILITY": "YES",
        "GCC_NO_COMMON_BLOCKS": "YES",
        "IPHONEOS_DEPLOYMENT_TARGET": DEPLOYMENT,
        "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
        "ONLY_ACTIVE_ARCH": "YES",
        "SDKROOT": "iphoneos",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG",
        "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
        "SWIFT_STRICT_CONCURRENCY": "minimal",
        "SWIFT_VERSION": "5.0",
    }
    release_settings = dict(common_settings)
    release_settings.update({
        "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
        "ENABLE_NS_ASSERTIONS": "NO",
        "MTL_ENABLE_DEBUG_INFO": "NO",
        "ONLY_ACTIVE_ARCH": "NO",
        "SWIFT_COMPILATION_MODE": "wholemodule",
        "SWIFT_OPTIMIZATION_LEVEL": "-O",
        "VALIDATE_PRODUCT": "YES",
    })
    release_settings.pop("ENABLE_TESTABILITY", None)
    release_settings.pop("SWIFT_ACTIVE_COMPILATION_CONDITIONS", None)

    target_settings = {
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
        "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
        "CODE_SIGN_STYLE": "Automatic",
        "CURRENT_PROJECT_VERSION": "1",
        "DEVELOPMENT_TEAM": "",
        "ENABLE_PREVIEWS": "YES",
        "GENERATE_INFOPLIST_FILE": "NO",
        "INFOPLIST_FILE": f"{APP}/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": ("$(inherited) @executable_path/Frameworks"),
        "MARKETING_VERSION": "7.0",
        "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "SUPPORTS_MACCATALYST": "NO",
        "SWIFT_EMIT_LOC_STRINGS": "YES",
        "TARGETED_DEVICE_FAMILY": "1",
    }

    def config_block(cid, name, settings, extra_comment):
        out = []
        out.append(f"\t\t{cid} /* {name} */ = {{")
        out.append("\t\t\tisa = XCBuildConfiguration;")
        out.append("\t\t\tbuildSettings = {")
        for key in sorted(settings):
            value = settings[key]
            if value == "":
                out.append(f"\t\t\t\t{key} = \"\";")
            elif value in ("YES", "NO") or value.startswith("-") or value.isdigit():
                out.append(f"\t\t\t\t{key} = {value};")
            else:
                escaped = value.replace('"', '\\"')
                out.append(f"\t\t\t\t{key} = \"{escaped}\";")
        out.append("\t\t\t};")
        out.append(f"\t\t\tname = {name};")
        out.append("\t\t};")
        return out

    add("/* Begin XCBuildConfiguration section */")
    lines.extend(config_block(oid("config", "project", "Debug"), "Debug", common_settings, ""))
    lines.extend(config_block(oid("config", "project", "Release"), "Release", release_settings, ""))
    lines.extend(config_block(oid("config", "target", "Debug"), "Debug", target_settings, ""))
    lines.extend(config_block(oid("config", "target", "Release"), "Release", target_settings, ""))
    add("/* End XCBuildConfiguration section */")
    add("")

    add("/* Begin XCConfigurationList section */")
    for scope in ("project", "target"):
        add(f"\t\t{oid('configlist', scope)} /* Build configuration list for {'PBXProject' if scope == 'project' else 'PBXNativeTarget'} \"MiosFlasher\" */ = {{")
        add("\t\t\tisa = XCConfigurationList;")
        add("\t\t\tbuildConfigurations = (")
        add(f"\t\t\t\t{oid('config', scope, 'Debug')} /* Debug */,")
        add(f"\t\t\t\t{oid('config', scope, 'Release')} /* Release */,")
        add("\t\t\t);")
        add("\t\t\tdefaultConfigurationIsVisible = 0;")
        add("\t\t\tdefaultConfigurationName = Release;")
        add("\t\t};")
    add("/* End XCConfigurationList section */")
    add("")
    add("\t};")
    add(f"\trootObject = {project} /* Project object */;")
    add("}")
    add("")

    output_dir = os.path.join(ROOT, "MiosFlasher.xcodeproj")
    os.makedirs(output_dir, exist_ok=True)
    with open(os.path.join(output_dir, "project.pbxproj"), "w") as handle:
        handle.write("\n".join(lines))
    print(f"wrote {os.path.join(output_dir, 'project.pbxproj')} ({len(swift_files)} swift files)")


if __name__ == "__main__":
    main()
