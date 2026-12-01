"""Run the unmodified porter on public samples, then independently compare encoded items/pixels."""
from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "deps"))
sys.path.insert(0, str(HERE))
import inspect_samples as audit
import pillow_heif


def pixels(path):
    image = pillow_heif.open_heif(path, convert_hdr_to_8bit=True)[0]
    return {"size": list(image.size), "mode": image.mode,
            "sha256": hashlib.sha256(bytes(image.data)).hexdigest()}


def compare(source, output):
    first = source.read_bytes()
    last = output.read_bytes()
    a = audit.p.discover_heic(first)
    b = audit.p.discover_heic(last)
    primary = [{"input_id": iid, "output_id": iid,
                "input_sha256": audit.sha(audit.payload(first, a, iid)),
                "output_sha256": audit.sha(audit.payload(last, b, iid))}
               for iid in a["primary_tiles"]]
    old_items = [{"id": iid, "type": info["type"], "sha256": audit.sha(audit.payload(first, a, iid)),
                  "output_sha256": audit.sha(audit.payload(last, b, iid)) if iid in b["infos"] else None}
                 for iid, info in a["infos"].items()]
    changed = [i for i in old_items if i["sha256"] != i["output_sha256"]]
    coded_properties = []
    for iid in a["primary_tiles"] + a["hdr_tiles"]:
        for kind in ("hvcC", "colr", "ispe", "pixi"):
            try:
                before = audit.p.property_box_bytes(first, a["props"], iid, kind)
                after = audit.p.property_box_bytes(last, b["props"], iid, kind)
            except Exception:
                continue
            coded_properties.append({"item_id": iid, "type": kind, "identical": before == after})
    pix_a, pix_b = pixels(source), pixels(output)
    detail = {"source": source.name, "output": output.name,
              "primary_tile_payloads_byte_identical": all(x["input_sha256"] == x["output_sha256"] for x in primary),
              "decoded_pixels_identical": pix_a == pix_b, "decoded_input": pix_a, "decoded_output": pix_b,
              "encoded_image_properties_identical": all(x["identical"] for x in coded_properties),
              "encoded_property_comparisons": len(coded_properties),
              "original_item_count": len(a["infos"]), "output_item_count": len(b["infos"]),
              "changed_existing_items": changed, "new_item_ids": sorted(set(b["infos"]) - set(a["infos"])),
              "primary_tile_hashes": primary}
    out_inventory = audit.inspect(output)
    detail["new_styles"] = {"styles_id": out_inventory["styles_id"],
                            "linear_thumbnail_id": out_inventory["linear_thumbnail_id"],
                            "style_delta_id": out_inventory["style_delta_id"],
                            "makernote_0x54": out_inventory["makernote_0x54"]}
    (HERE / "verification" / (output.name + ".json")).write_text(json.dumps(detail, indent=2), encoding="utf-8")
    return {k: v for k, v in detail.items() if k != "primary_tile_hashes"}


def main():
    folder = HERE / "verification"
    folder.mkdir(exist_ok=True)
    env = os.environ.copy()
    env["PYTHONPATH"] = str(HERE / "deps")
    env["PATH"] = str(audit.REPO / "tools") + os.pathsep + env["PATH"]
    cases = [
        ("D84_iPhone15_IMG_1277.HEIC", ["--sdr", "--linear-thumb", "reuse-thumbnail", "--scene-stats", "donor", "--light-maps", "flat"]),
        ("D81_iPhone15_IMG_2873.HEIC", ["--sdr", "--linear-thumb", "reuse-thumbnail", "--scene-stats", "donor", "--light-maps", "flat"]),
        ("libheif_iphone15pro_ios18_IMG_1159.HEIC", ["--linear-thumb", "generate", "--scene-stats", "target", "--light-maps", "target"]),
    ]
    summary = []
    for filename, flags in cases:
        source = HERE / "samples" / filename
        output = folder / (source.stem + "_ported.HEIC")
        args = [sys.executable, str(audit.REPO / "photographic_style_port.py"), "patch", str(source), str(output),
                "--texture", "off", "--graph", "photo", "--report", *flags]
        process = subprocess.run(args, env=env, capture_output=True, text=True)
        (folder / (source.stem + ".log")).write_text(process.stdout + process.stderr, encoding="utf-8")
        record = {"source": filename, "command_flags": flags, "exit_code": process.returncode,
                  "experimental_SDR_flag": "--sdr" in flags}
        if process.returncode == 0:
            record["comparison"] = compare(source, output)
        else:
            record["error"] = process.stderr[-2000:]
        summary.append(record)
        print(json.dumps(record, ensure_ascii=True))
    (HERE / "verification-summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
