#!/usr/bin/env python3
"""Regenerate the small, dependency-free CrossLane Xcode project.

The project is checked in so XcodeGen is not required.  Run this script after
adding a source file, then review the resulting project.pbxproj diff.
"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "Crosslane.xcodeproj" / "project.pbxproj"


def oid(key: str) -> str:
    return hashlib.sha256(("CrossLane/" + key).encode()).hexdigest()[:24].upper()


sections: dict[str, list[str]] = {}


def add(section: str, key: str, body: str) -> str:
    ident = oid(key)
    sections.setdefault(section, []).append(f"\t\t{ident} /* {key} */ = {body};")
    return ident


def ref(key: str) -> str:
    return oid(key)


app_sources = [
    "AppModel.swift", "BoostTest.swift", "CrosslaneApp.swift", "LinkNotifier.swift",
    "ProxyController.swift", "StatsSampler.swift", "SystemExtensionController.swift", "Views.swift",
]
extension_sources = ["FlowAdapters.swift", "FlowEndpoint.swift", "ProxyProvider.swift", "TCPFlowSession.swift", "UDPFlowSession.swift", "main.swift"]
app_frameworks = ["AppKit", "SwiftUI", "Combine", "Network", "NetworkExtension", "SystemExtensions", "ServiceManagement", "UserNotifications", "SystemConfiguration"]
extension_frameworks = ["Network", "NetworkExtension", "SystemConfiguration"]

# File references and source build files.
for group, names in (("App", app_sources), ("Extension", extension_sources)):
    for name in names:
        key = f"{group}-file-{name}"
        add("PBXFileReference", key, f'{{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = "<group>"; }}')
        add("PBXBuildFile", f"{group}-build-{name}", f"{{isa = PBXBuildFile; fileRef = {ref(key)} /* {name} */; }}")

for name in ["Info.plist", "Crosslane.entitlements", "Crosslane.DeveloperID.entitlements"]:
    add("PBXFileReference", f"App-file-{name}", f'{{isa = PBXFileReference; lastKnownFileType = text; path = {name}; sourceTree = "<group>"; }}')
for name in ["Info.plist", "CrosslaneProxy.entitlements", "CrosslaneProxy.DeveloperID.entitlements"]:
    add("PBXFileReference", f"Extension-file-{name}", f'{{isa = PBXFileReference; lastKnownFileType = text; path = {name}; sourceTree = "<group>"; }}')
add("PBXFileReference", "Package.swift", '{isa = PBXFileReference; lastKnownFileType = text.script.swift; path = Package.swift; sourceTree = "<group>"; }')

app_product = add("PBXFileReference", "product-app", '{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Crosslane.app; sourceTree = BUILT_PRODUCTS_DIR; }')
proxy_product = add("PBXFileReference", "product-proxy", '{isa = PBXFileReference; explicitFileType = "wrapper.system-extension"; includeInIndex = 0; path = CrosslaneProxy.systemextension; sourceTree = BUILT_PRODUCTS_DIR; }')

# Framework references and target linkage.
for framework in sorted(set(app_frameworks + extension_frameworks)):
    add("PBXFileReference", f"framework-{framework}", f'{{isa = PBXFileReference; lastKnownFileType = wrapper.framework; name = {framework}.framework; path = System/Library/Frameworks/{framework}.framework; sourceTree = SDKROOT; }}')
for target, frameworks in (("App", app_frameworks), ("Extension", extension_frameworks)):
    for framework in frameworks:
        add("PBXBuildFile", f"{target}-framework-{framework}", f"{{isa = PBXBuildFile; fileRef = {ref('framework-' + framework)} /* {framework}.framework */; }}")

# Local Swift package and product dependencies.
package_ref = add("XCLocalSwiftPackageReference", "package-root", '{isa = XCLocalSwiftPackageReference; relativePath = "./"; }')
for target in ("App", "Extension"):
    product_dependency = add("XCSwiftPackageProductDependency", f"{target}-package-product", f"{{isa = XCSwiftPackageProductDependency; package = {package_ref} /* CrossLane */; productName = CrosslaneCore; }}")
    add("PBXBuildFile", f"{target}-package-build", f"{{isa = PBXBuildFile; productRef = {product_dependency} /* CrosslaneCore */; }}")

# Groups.
app_children = ",\n".join(f"\t\t\t\t{ref('App-file-' + name)} /* {name} */" for name in app_sources + ["Info.plist", "Crosslane.entitlements", "Crosslane.DeveloperID.entitlements"])
extension_children = ",\n".join(f"\t\t\t\t{ref('Extension-file-' + name)} /* {name} */" for name in extension_sources + ["Info.plist", "CrosslaneProxy.entitlements", "CrosslaneProxy.DeveloperID.entitlements"])
framework_children = ",\n".join(f"\t\t\t\t{ref('framework-' + name)} /* {name}.framework */" for name in sorted(set(app_frameworks + extension_frameworks)))
add("PBXGroup", "group-app", f"{{isa = PBXGroup; children = (\n{app_children},\n\t\t\t); path = App; sourceTree = \"<group>\"; }}")
add("PBXGroup", "group-extension", f"{{isa = PBXGroup; children = (\n{extension_children},\n\t\t\t); path = Extension; sourceTree = \"<group>\"; }}")
add("PBXGroup", "group-frameworks", f"{{isa = PBXGroup; children = (\n{framework_children},\n\t\t\t); name = Frameworks; sourceTree = \"<group>\"; }}")
add("PBXGroup", "group-products", f"{{isa = PBXGroup; children = (\n\t\t\t\t{app_product} /* Crosslane.app */,\n\t\t\t\t{proxy_product} /* CrosslaneProxy.systemextension */,\n\t\t\t); name = Products; sourceTree = \"<group>\"; }}")
add("PBXGroup", "group-main", f"{{isa = PBXGroup; children = (\n\t\t\t\t{ref('group-app')} /* App */,\n\t\t\t\t{ref('group-extension')} /* Extension */,\n\t\t\t\t{ref('group-frameworks')} /* Frameworks */,\n\t\t\t\t{ref('Package.swift')} /* Package.swift */,\n\t\t\t\t{ref('group-products')} /* Products */,\n\t\t\t); sourceTree = \"<group>\"; }}")

# Build phases.
app_source_files = ",\n".join(f"\t\t\t\t{ref('App-build-' + name)} /* {name} in Sources */" for name in app_sources)
extension_source_files = ",\n".join(f"\t\t\t\t{ref('Extension-build-' + name)} /* {name} in Sources */" for name in extension_sources)
add("PBXSourcesBuildPhase", "phase-app-sources", f"{{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (\n{app_source_files},\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; }}")
add("PBXSourcesBuildPhase", "phase-extension-sources", f"{{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (\n{extension_source_files},\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; }}")
for target, frameworks in (("App", app_frameworks), ("Extension", extension_frameworks)):
    files = [f"{target}-framework-{name}" for name in frameworks] + [f"{target}-package-build"]
    children = ",\n".join(f"\t\t\t\t{ref(name)} /* linked */" for name in files)
    add("PBXFrameworksBuildPhase", f"phase-{target.lower()}-frameworks", f"{{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (\n{children},\n\t\t\t); runOnlyForDeploymentPostprocessing = 0; }}")
    add("PBXResourcesBuildPhase", f"phase-{target.lower()}-resources", "{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }")
add("PBXBuildFile", "App-embed-proxy", f"{{isa = PBXBuildFile; fileRef = {proxy_product} /* CrosslaneProxy.systemextension */; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }}")
add("PBXCopyFilesBuildPhase", "phase-app-embed", f"{{isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = \"$(SYSTEM_EXTENSIONS_FOLDER_PATH)\"; dstSubfolderSpec = 16; files = (\n\t\t\t\t{ref('App-embed-proxy')} /* CrosslaneProxy.systemextension in Embed System Extensions */,\n\t\t\t); name = \"Embed System Extensions\"; runOnlyForDeploymentPostprocessing = 0; }}")

# Target dependency.
add("PBXContainerItemProxy", "proxy-app-to-extension", f"{{isa = PBXContainerItemProxy; containerPortal = {ref('project')}; proxyType = 1; remoteGlobalID = {ref('target-extension')}; remoteInfo = CrosslaneProxy; }}")
add("PBXTargetDependency", "dependency-app-extension", f"{{isa = PBXTargetDependency; target = {ref('target-extension')}; targetProxy = {ref('proxy-app-to-extension')}; }}")

# Build configurations.
common = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "COPY_PHASE_STRIP": "NO",
    "GCC_C_LANGUAGE_STANDARD": "gnu17",
    "SWIFT_STRICT_CONCURRENCY": "minimal",
    "SWIFT_VERSION": "5.0",
}

def settings(direct: dict[str, str], name: str) -> str:
    items = []
    for key, value in sorted(direct.items()):
        items.append(f"\t\t\t\t{key} = {value};")
    return (
        "{isa = XCBuildConfiguration;\n"
        "\t\t\tbuildSettings = {\n"
        + "\n".join(items)
        + "\n\t\t\t};\n"
        + f"\t\t\tname = {name};\n"
        + "\t\t}"
    )

for configuration in ("Debug", "Release"):
    debug = configuration == "Debug"
    project_settings = dict(common)
    project_settings.update({
        "DEBUG_INFORMATION_FORMAT": "dwarf" if debug else '"dwarf-with-dsym"',
        "ENABLE_TESTABILITY": "YES" if debug else "NO",
        "GCC_OPTIMIZATION_LEVEL": "0" if debug else "s",
        "GCC_PREPROCESSOR_DEFINITIONS": '("DEBUG=1", "$(inherited)")' if debug else '"$(inherited)"',
        "ONLY_ACTIVE_ARCH": "YES" if debug else "NO",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG" if debug else "",
        "SWIFT_OPTIMIZATION_LEVEL": "-Onone" if debug else "-O",
    })
    if not debug:
        project_settings.pop("SWIFT_ACTIVE_COMPILATION_CONDITIONS")
    add("XCBuildConfiguration", f"project-{configuration}", settings(project_settings, configuration))

    for target in ("App", "Extension"):
        target_settings = dict(common)
        target_settings.update({
            "CODE_SIGN_STYLE": "Automatic",
            "COMBINE_HIDPI_IMAGES": "YES",
            "CURRENT_PROJECT_VERSION": "1",
            "ENABLE_HARDENED_RUNTIME": "YES",
            "GENERATE_INFOPLIST_FILE": "NO",
            "MACOSX_DEPLOYMENT_TARGET": "15.0",
            "MARKETING_VERSION": "1.0",
            "PRODUCT_NAME": '"$(TARGET_NAME)"',
            "SDKROOT": "macosx",
            "SUPPORTED_PLATFORMS": "macosx",
        })
        if target == "App":
            target_settings.update({
                "CODE_SIGN_ENTITLEMENTS": "App/Crosslane.entitlements",
                "INFOPLIST_FILE": "App/Info.plist",
                "LD_RUNPATH_SEARCH_PATHS": '("$(inherited)", "@executable_path/../Frameworks")',
                "PRODUCT_BUNDLE_IDENTIFIER": "com.yonesh.crosslane",
            })
        else:
            target_settings.update({
                "CODE_SIGN_ENTITLEMENTS": "Extension/CrosslaneProxy.entitlements",
                "INFOPLIST_FILE": "Extension/Info.plist",
                "PRODUCT_BUNDLE_IDENTIFIER": "com.yonesh.crosslane.proxy",
                "PRODUCT_BUNDLE_PACKAGE_TYPE": '"XPC!"',
                "SKIP_INSTALL": "YES",
            })
        add("XCBuildConfiguration", f"{target}-{configuration}", settings(target_settings, configuration))

for owner, configurations in (("project", "project"), ("App", "App"), ("Extension", "Extension")):
    children = ",\n".join(f"\t\t\t\t{ref(configurations + '-' + config)} /* {config} */" for config in ("Debug", "Release"))
    add("XCConfigurationList", f"config-list-{owner}", f"{{isa = XCConfigurationList; buildConfigurations = (\n{children},\n\t\t\t); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }}")

# Native targets.
add("PBXNativeTarget", "target-app", f"""{{isa = PBXNativeTarget;
			buildConfigurationList = {ref('config-list-App')} /* Build configuration list for PBXNativeTarget "Crosslane" */;
			buildPhases = (
				{ref('phase-app-sources')} /* Sources */,
				{ref('phase-app-frameworks')} /* Frameworks */,
				{ref('phase-app-resources')} /* Resources */,
				{ref('phase-app-embed')} /* Embed System Extensions */,
			);
			buildRules = ();
			dependencies = (
				{ref('dependency-app-extension')} /* PBXTargetDependency */,
			);
			name = Crosslane;
			packageProductDependencies = (
				{ref('App-package-product')} /* CrosslaneCore */,
			);
			productName = Crosslane;
			productReference = {app_product} /* Crosslane.app */;
			productType = "com.apple.product-type.application";
		}}""")
add("PBXNativeTarget", "target-extension", f"""{{isa = PBXNativeTarget;
			buildConfigurationList = {ref('config-list-Extension')} /* Build configuration list for PBXNativeTarget "CrosslaneProxy" */;
			buildPhases = (
				{ref('phase-extension-sources')} /* Sources */,
				{ref('phase-extension-frameworks')} /* Frameworks */,
				{ref('phase-extension-resources')} /* Resources */,
			);
			buildRules = ();
			dependencies = ();
			name = CrosslaneProxy;
			packageProductDependencies = (
				{ref('Extension-package-product')} /* CrosslaneCore */,
			);
			productName = CrosslaneProxy;
			productReference = {proxy_product} /* CrosslaneProxy.systemextension */;
			productType = "com.apple.product-type.system-extension";
		}}""")

# Project last so all IDs are known.
add("PBXProject", "project", f"""{{isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = YES;
				LastSwiftMigration = 1600;
				LastUpgradeCheck = 1600;
				TargetAttributes = {{
					{ref('target-app')} = {{CreatedOnToolsVersion = 16.0; }};
					{ref('target-extension')} = {{CreatedOnToolsVersion = 16.0; }};
				}};
			}};
			buildConfigurationList = {ref('config-list-project')} /* Build configuration list for PBXProject "Crosslane" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (en, Base,);
			mainGroup = {ref('group-main')};
			packageReferences = (
				{package_ref} /* CrossLane */,
			);
			productRefGroup = {ref('group-products')} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{ref('target-app')} /* Crosslane */,
				{ref('target-extension')} /* CrosslaneProxy */,
			);
		}}""")

order = [
    "PBXBuildFile", "PBXContainerItemProxy", "PBXCopyFilesBuildPhase", "PBXFileReference",
    "PBXFrameworksBuildPhase", "PBXGroup", "PBXNativeTarget", "PBXProject",
    "PBXResourcesBuildPhase", "PBXSourcesBuildPhase", "PBXTargetDependency",
    "XCBuildConfiguration", "XCConfigurationList", "XCLocalSwiftPackageReference",
    "XCSwiftPackageProductDependency",
]
lines = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {", "\t};", "\tobjectVersion = 56;", "\tobjects = {"]
for section in order:
    lines.append(f"\n/* Begin {section} section */")
    lines.extend(sections.get(section, []))
    lines.append(f"/* End {section} section */")
lines.extend(["\t};", f"\trootObject = {ref('project')} /* Project object */;", "}", ""])
OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text("\n".join(lines))
print(f"Wrote {OUT.relative_to(ROOT)}")
