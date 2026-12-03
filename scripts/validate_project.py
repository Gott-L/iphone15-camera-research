#!/usr/bin/env python3
"""Structural validation on any platform; this does not compile Swift or emulate iOS."""
from pathlib import Path
import json
import plistlib
import re
import runpy
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent
namespace = runpy.run_path(str(ROOT / "scripts/generate_project.py"))
generated = namespace["generate"]()
for name, contents in generated.items():
    assert (ROOT / name).read_text(encoding="utf-8") == contents, "Stale generated file: " + name
objects = namespace["objects"]
for key, item in objects.items():
    assert re.fullmatch(r"[0-9A-F]{24}", key), "Invalid PBX object ID"
    for name in ["fileRef", "target", "targetProxy", "containerPortal", "remoteGlobalIDString", "buildConfigurationList", "mainGroup", "productReference", "productRefGroup"]:
        if name in item:
            assert item[name] in objects, f"Unresolved {name} in {key}"
    for name in ["children", "files", "targets", "buildPhases", "dependencies", "buildConfigurations"]:
        for reference in item.get(name, []):
            assert reference in objects, f"Unresolved {name} reference {reference}"
    if item["isa"] == "PBXFileReference" and item.get("sourceTree") == "SOURCE_ROOT":
        assert (ROOT / item["path"]).exists(), "Missing file: " + item["path"]
info = plistlib.loads((ROOT / "PaletteCamera/Info.plist").read_bytes())
assert info["CFBundleVersion"] == "$(CURRENT_PROJECT_VERSION)", "Use the Xcode build setting for the app version"
assert info["NSCameraUsageDescription"]
assert info["NSPhotoLibraryAddUsageDescription"]
assert info["NSPhotoLibraryUsageDescription"], "System Photos browsing requires a declared read-purpose string"
scheme = ET.parse(ROOT / "PaletteCamera.xcodeproj/xcshareddata/xcschemes/PaletteCamera.xcscheme")
for reference in scheme.findall(".//BuildableReference"):
    assert reference.attrib["BlueprintIdentifier"] in objects
profiles = ROOT / "Vendor/StylePortCore/Resources/Profiles"
for name in ["45-15", "48-12"]:
    directory = profiles / name
    manifest = json.loads((directory / "manifest.json").read_text(encoding="utf-8"))
    assert manifest["format"] == "smartstyle-port-donor-profile"
    for stem in ["ftyp", "meta", "makernote_0x54"]:
        assert (directory / (stem + ".bin")).stat().st_size > 0
    for item_id in manifest["retained_external_items"]:
        assert (directory / "payloads" / (str(item_id) + ".bin")).stat().st_size > 0
print(f"Validated {len(objects)} project objects, Info.plist, scheme, source paths and donor profiles.")
print("Swift compilation, simulator execution, signing and Photos behavior remain unverified here.")

