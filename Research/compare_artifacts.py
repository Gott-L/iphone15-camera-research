"""Read-only inventory of extracted camera artifacts; no device or network access.

Usage: python compare_artifacts.py --left extracted/15 --right extracted/16 --out evidence.json
Full hashes, Mach-O sections and imports are evidence; they do not establish runtime behavior.
"""
from __future__ import annotations
import argparse
import hashlib
import json
import re
import struct
from pathlib import Path

KEYWORDS = re.compile(r"smart.?style|photographic.?style|semantic.?style|style.?renderer|style.?engine|style.?learn|style.?delta|linear.?thumbnail|scene.?stat|tone.?map|noise.?reduc|denois|deep.?fusion|photonic|gain.?map|isp.?capture", re.I)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def file_hash(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def cstring(data: bytes, offset: int, limit: int | None = None) -> str:
    if offset < 0 or offset >= len(data):
        return ""
    stop = data.find(b"\0", offset, limit if limit is not None else len(data))
    if stop < 0:
        stop = limit if limit is not None else len(data)
    return data[offset:stop].decode("utf-8", errors="replace")


def macho(data: bytes) -> dict | None:
    """Parse bounded 64-bit Mach-O load commands, sections and defined/imported symbols."""
    if len(data) < 32:
        return None
    slice_offset = 0
    if data[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf", b"\xbe\xba\xfe\xca", b"\xbf\xba\xfe\xca"):
        order = ">" if data[:2] == b"\xca\xfe" else "<"
        fat64 = data[:4] in (b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca")
        count = struct.unpack_from(order + "I", data, 4)[0]
        stride = 32 if fat64 else 20
        candidates = []
        for index in range(min(count, 64)):
            at = 8 + index * stride
            if at + stride > len(data):
                raise ValueError("Truncated fat architecture table")
            if fat64:
                cpu, subtype, offset, size, _, _ = struct.unpack_from(order + "IIQQII", data, at)
            else:
                cpu, subtype, offset, size, _ = struct.unpack_from(order + "IIIII", data, at)
            if offset + size > len(data):
                raise ValueError("Fat slice exceeds file")
            candidates.append((cpu != 0x0100000C, offset, size))
        if not candidates:
            return None
        _, slice_offset, size = sorted(candidates)[0]
        data = data[slice_offset:slice_offset + size]
    if data[:4] == b"\xcf\xfa\xed\xfe":
        order = "<"
    elif data[:4] == b"\xfe\xed\xfa\xcf":
        order = ">"
    else:
        return None
    _, cpu, subtype, kind, count, command_bytes, flags, _ = struct.unpack_from(order + "8I", data)
    end = 32 + command_bytes
    if end > len(data) or count > command_bytes // 8:
        raise ValueError("Invalid Mach-O command table")
    result = {"slice_offset": slice_offset, "cpu_type": cpu, "cpu_subtype": subtype,
              "file_type": kind, "flags": flags, "uuid": None, "dependencies": [], "sections": [],
              "matching_symbols": [], "matching_strings": []}
    position = 32
    symbol_table = None
    for _ in range(count):
        if position + 8 > end:
            raise ValueError("Truncated load command")
        command, length = struct.unpack_from(order + "II", data, position)
        if length < 8 or position + length > end:
            raise ValueError("Invalid load command length")
        raw = data[position:position + length]
        base_command = command & 0x7FFFFFFF
        if base_command == 0x1B and length >= 24:
            result["uuid"] = raw[8:24].hex()
        elif base_command in (0xC, 0xD, 0x18, 0x1F, 0x20, 0x23) and length >= 24:
            name_offset = struct.unpack_from(order + "I", raw, 8)[0]
            name = cstring(raw, name_offset)
            if base_command == 0xD:
                result["install_name"] = name
            else:
                result["dependencies"].append(name)
        elif base_command == 0x2 and length >= 24:
            symbol_table = struct.unpack_from(order + "4I", raw, 8)
        elif base_command == 0x19 and length >= 72:
            section_count = struct.unpack_from(order + "I", raw, 64)[0]
            if 72 + section_count * 80 > length:
                raise ValueError("Truncated segment sections")
            for index in range(section_count):
                at = 72 + index * 80
                section_name = raw[at:at + 16].split(b"\0", 1)[0].decode("ascii", "replace")
                segment_name = raw[at + 16:at + 32].split(b"\0", 1)[0].decode("ascii", "replace")
                address, size, offset = struct.unpack_from(order + "QQI", raw, at + 32)
                section_flags = struct.unpack_from(order + "I", raw, at + 64)[0]
                is_zerofill = (section_flags & 0xFF) in (1, 0xC, 0x12)
                digest = None
                if not is_zerofill:
                    if offset + size > len(data):
                        raise ValueError("Section exceeds Mach-O slice")
                    digest = sha256(data[offset:offset + size])
                result["sections"].append({"segment": segment_name, "section": section_name,
                    "address": address, "offset": offset, "size": size, "sha256": digest})
        position += length
    if symbol_table:
        offset, count, strings_offset, strings_size = symbol_table
        if offset + count * 16 > len(data) or strings_offset + strings_size > len(data):
            raise ValueError("Symbol table exceeds Mach-O slice")
        for index in range(count):
            name_index, symbol_type, section, description, address = struct.unpack_from(order + "IBBHQ", data, offset + index * 16)
            if name_index >= strings_size:
                continue
            name = cstring(data, strings_offset + name_index, strings_offset + strings_size)
            if KEYWORDS.search(name):
                result["matching_symbols"].append({"name": name, "address": address,
                    "type": symbol_type, "section": section, "undefined": (symbol_type & 0x0E) == 0})
    for match in re.finditer(rb"[\x20-\x7e]{5,}", data):
        value = match.group().decode("ascii")
        if KEYWORDS.search(value):
            result["matching_strings"].append({"offset": slice_offset + match.start(), "text": value[:2000]})
            if len(result["matching_strings"]) >= 20000:
                result["strings_truncated"] = True
                break
    return result


def inventory(root: Path) -> dict:
    result = {}
    for path in sorted(root.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        size = path.stat().st_size
        item = {"size": size, "sha256": file_hash(path)}
        if size <= 256 * 1024 * 1024:
            try:
                parsed = macho(path.read_bytes())
                if parsed is not None:
                    item["macho"] = parsed
            except (ValueError, struct.error) as error:
                item["parse_error"] = str(error)
        else:
            item["macho_parse_skipped"] = "File exceeds 256 MiB; use ipsw for dyld caches."
        result[path.relative_to(root).as_posix()] = item
    return result


def compare(left: dict, right: dict) -> dict:
    result = {}
    for name in sorted(set(left) | set(right)):
        a, b = left.get(name), right.get(name)
        if a is None or b is None:
            result[name] = {"status": "only-right" if a is None else "only-left"}
            continue
        entry = {"status": "byte-identical" if a["sha256"] == b["sha256"] else "different"}
        if "macho" in a and "macho" in b:
            def sections(item):
                return {(s["segment"], s["section"]): s for s in item["macho"]["sections"]}
            sa, sb = sections(a), sections(b)
            entry["sections"] = [{"segment": key[0], "section": key[1],
                "identical": key in sa and key in sb and sa[key]["sha256"] is not None and sa[key]["sha256"] == sb[key]["sha256"],
                "left_sha256": sa.get(key, {}).get("sha256"), "right_sha256": sb.get(key, {}).get("sha256")}
                for key in sorted(set(sa) | set(sb))]
        result[name] = entry
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--left", type=Path, required=True)
    parser.add_argument("--right", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    left, right = inventory(args.left), inventory(args.right)
    report = {"format": 1, "scope": "Extracted input files only; not runtime or ISP equivalence.",
        "left": str(args.left.resolve()), "right": str(args.right.resolve()),
        "left_inventory": left, "right_inventory": right, "comparison": compare(left, right)}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps({"left_files": len(left), "right_files": len(right),
        "identical": sum(x["status"] == "byte-identical" for x in report["comparison"].values()), "out": str(args.out)}))


if __name__ == "__main__":
    main()
