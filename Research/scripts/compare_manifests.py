#!/usr/bin/env python3
"""Compare declarations in Apple BuildManifests, not the bytes of full OS images."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import plistlib

DEVICES = ("iPhone15,4", "iPhone17,3", "iPhone17,5")
BOARDS = {"iPhone15,4": "d37ap", "iPhone17,3": "d47ap", "iPhone17,5": "v59ap"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sample_directory", type=Path)
    args = parser.parse_args()
    root = args.sample_directory.resolve()
    rows, manifests = [], {}
    for device in DEVICES:
        folder = root / device
        raw = (folder / "BuildManifest.plist").read_bytes()
        manifest = plistlib.loads(raw)
        archive = {entry["name"]: entry for entry in json.loads((folder / "archive.members.json").read_bytes())}
        # Compare normal customer erase/upgrade identities, not research/recovery OS images.
        identities = [identity for identity in manifest["BuildIdentities"]
                      if identity["Info"]["DeviceClass"].lower() == BOARDS[device]
                      and identity["Info"].get("Variant") in {
                          "Customer Erase Install (IPSW)", "Customer Upgrade Install (IPSW)"}]
        manifests[device] = {"ProductBuildVersion": manifest["ProductBuildVersion"], "ProductVersion": manifest["ProductVersion"],
                             "SupportedProductTypes": manifest["SupportedProductTypes"],
                             "local_manifest_sha256": hashlib.sha256(raw).hexdigest(),
                             "target_board_identity_count": len(identities)}
        for identity_index, identity in enumerate(identities):
            info = identity["Info"]
            for component, value in identity["Manifest"].items():
                component_info = value.get("Info", {})
                path = component_info.get("Path")
                member = archive.get(path, {})
                digest = value.get("Digest")
                rows.append({"device": device, "board": info["DeviceClass"], "build": manifest["ProductBuildVersion"],
                             "identity_index": identity_index, "variant": info.get("Variant"), "restore_behavior": info.get("RestoreBehavior"),
                             "component": component, "path": path,
                             "manifest_digest_hex": digest.hex() if isinstance(digest, bytes) else None,
                             "manifest_hash_method": component_info.get("HashMethod"),
                             "zip_uncompressed_size": member.get("uncompressed_size"),
                             "zip_compressed_size": member.get("compressed_size"),
                             "zip_crc32": member.get("crc32"),
                             "identity_os_size": info.get("OSDiskImageSize"),
                             "identity_systemos_size": info.get("Cryptex1,SystemOSSize"),
                             "local_component_hash_verified": False})
    names = sorted(set(row["component"] for row in rows))
    comparisons = []
    for name in names:
        relevant = [row for row in rows if row["component"] == name]
        device_sets = {}
        for device in DEVICES:
            unique = {(row["path"], row["manifest_digest_hex"], row["zip_uncompressed_size"]) for row in relevant if row["device"] == device}
            device_sets[device] = sorted(unique, key=str)
        all_present = all(device_sets.values())
        fingerprints = [set(values) for values in device_sets.values()]
        digest_sets = [{value[1] for value in values if value[1]} for values in device_sets.values()]
        comparisons.append({"component": name, "all_three_present": all_present,
                            "same_path_digest_size_declarations": all_present and all(values == fingerprints[0] for values in fingerprints[1:]),
                            "same_nonempty_digest_declarations": all_present and bool(digest_sets[0]) and all(values == digest_sets[0] for values in digest_sets[1:]),
                            "by_device": device_sets,
                            "evidence_scope": "Apple BuildManifest declaration and ZIP central-directory metadata only; full component not downloaded or hashed"})
    report = {"status": "PUBLIC_SAME_BUILD_MANIFEST_COMPARISON_COMPLETE; NOT_USER_DEVICE_EVIDENCE",
              "identity_scope": "Only exact normal Customer Erase/Upgrade Install (IPSW) variants; research and recovery excluded",
              "builds": sorted({entry["ProductBuildVersion"] for entry in manifests.values()}),
              "local_manifest_files": manifests,
              "camera_app_bytes_compared": False, "dyld_framework_bytes_compared": False,
              "components": comparisons}
    (root / "manifest-comparison.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    with (root / "manifest-components.csv").open("w", newline="", encoding="utf-8-sig") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    interesting = [entry for entry in comparisons if entry["component"] in {"OS", "SystemOS", "Cryptex1,SystemOS", "Cryptex1,AppOS", "RestoreRamDisk", "KernelCache", "DeviceTree", "RestoreDeviceTree", "ISP"}]
    print(json.dumps({**{key: value for key, value in report.items() if key != "components"}, "selected_components": interesting}, indent=2))


if __name__ == "__main__":
    main()
