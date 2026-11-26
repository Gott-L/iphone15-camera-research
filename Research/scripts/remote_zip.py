#!/usr/bin/env python3
"""Read an IPSW ZIP directory and selected small members via strict HTTP byte ranges.

No whole-file fallback, device access, filesystem mounting, or code execution. Supports ZIP64.
An explicit build or URL is required; a public sample must not be called the user's build.
"""
import argparse
import base64
import datetime as dt
import hashlib
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import struct
import urllib.request
import zlib

BASE = Path(__file__).resolve().parent


class RemoteZip:
    def __init__(self, url, size=None, max_total=32 * 1024 * 1024):
        self.url, self.size = url, size
        self.max_total, self.total = max_total, 0
        self.requests = []
        self.members = []
        self.etag = None

    def read_range(self, start, length):
        if length < 0 or start < 0 or self.total + length > self.max_total:
            raise ValueError("Range exceeds the configured total transfer limit")
        if not length:
            return b""
        headers = {"User-Agent": "ReadOnly-IPSW-Research/1.0", "Accept-Encoding": "identity",
                   "Range": f"bytes={start}-{start + length - 1}"}
        if self.etag:
            headers["If-Range"] = self.etag
        request = urllib.request.Request(self.url, headers=headers)
        with urllib.request.urlopen(request, timeout=40) as response:
            receipt = {"range": headers["Range"], "status": response.status, "url": response.url,
                       "headers": dict(response.headers), "at_utc": dt.datetime.now(dt.timezone.utc).isoformat()}
            self.requests.append(receipt)
            # An ignored Range must never become a many-gigabyte full download.
            if response.status != 206:
                raise ValueError(f"Server returned {response.status}; aborting without reading a full IPSW")
            etag = response.headers.get("ETag")
            if self.etag is not None and etag != self.etag:
                raise ValueError("Origin ETag changed while reading the ZIP")
            if etag and not etag.startswith("W/"):
                self.etag = etag
            match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", response.headers.get("Content-Range", ""))
            if not match or tuple(map(int, match.groups()[:2])) != (start, start + length - 1):
                raise ValueError("Unexpected Content-Range")
            total = int(match[3])
            if self.size is not None and total != self.size:
                raise ValueError("IPSW size disagrees with API metadata or previous range")
            self.size = total
            data = response.read(length + 1)
            self.total += len(data)
            receipt["bytes_read"] = len(data)
            receipt["sha256"] = hashlib.sha256(data).hexdigest()
            if len(data) != length:
                raise ValueError("Range length mismatch")
            return data

    def directory(self):
        if self.size is None:
            request = urllib.request.Request(self.url, method="HEAD", headers={"User-Agent": "ReadOnly-IPSW-Research/1.0"})
            with urllib.request.urlopen(request, timeout=40) as response:
                self.size = int(response.headers["Content-Length"])
                self.requests.append({"method": "HEAD", "status": response.status, "headers": dict(response.headers)})
        tail_size = min(self.size, 65557)
        tail_start = self.size - tail_size
        tail = self.read_range(tail_start, tail_size)
        eocd = tail.rfind(b"PK\x05\x06")
        if eocd < 0 or len(tail) - eocd < 22:
            raise ValueError("ZIP EOCD not found")
        _, disk, cd_disk, entries_disk, entries, cd_size, cd_offset, comment_size = struct.unpack_from("<4s4H2IH", tail, eocd)
        if eocd + 22 + comment_size != len(tail):
            raise ValueError("EOCD comment length mismatch")
        if disk or cd_disk:
            raise ValueError("Multi-disk ZIP unsupported")
        if entries == 65535 or cd_size == 0xffffffff or cd_offset == 0xffffffff:
            locator_at = tail_start + eocd - 20
            locator = self.read_range(locator_at, 20)
            signature, zip_disk, offset, disks = struct.unpack("<4sIQI", locator)
            if signature != b"PK\x06\x07" or zip_disk or disks != 1:
                raise ValueError("Invalid ZIP64 locator")
            record = self.read_range(offset, 56)
            if record[:4] != b"PK\x06\x06":
                raise ValueError("Invalid ZIP64 EOCD")
            entries, cd_size, cd_offset = struct.unpack_from("<QQQ", record, 32)
        if cd_size > 24 * 1024 * 1024 or cd_offset + cd_size > self.size:
            raise ValueError("Unexpected central directory size or offset")
        directory = self.read_range(cd_offset, cd_size)
        position, members = 0, []
        for _ in range(entries):
            values = struct.unpack_from("<4s6H3I5H2I", directory, position)
            if values[0] != b"PK\x01\x02":
                raise ValueError("Central directory signature mismatch")
            flags, method, crc, compressed, uncompressed = values[3], values[4], values[7], values[8], values[9]
            name_len, extra_len, comment_len, offset = values[10], values[11], values[12], values[16]
            raw_name = directory[position + 46:position + 46 + name_len]
            name = raw_name.decode("utf-8" if flags & 0x800 else "cp437")
            extra = directory[position + 46 + name_len:position + 46 + name_len + extra_len]
            cursor = 0
            while cursor + 4 <= len(extra):
                tag, length = struct.unpack_from("<HH", extra, cursor)
                payload = extra[cursor + 4:cursor + 4 + length]
                if tag == 1:
                    at = 0
                    if uncompressed == 0xffffffff:
                        uncompressed = struct.unpack_from("<Q", payload, at)[0]
                        at += 8
                    if compressed == 0xffffffff:
                        compressed = struct.unpack_from("<Q", payload, at)[0]
                        at += 8
                    if offset == 0xffffffff:
                        offset = struct.unpack_from("<Q", payload, at)[0]
                cursor += 4 + length
            members.append({"name": name, "compression": method, "flags": flags, "crc32": f"{crc:08x}",
                            "compressed_size": compressed, "uncompressed_size": uncompressed, "local_header_offset": offset})
            position += 46 + name_len + extra_len + comment_len
        self.members = members
        return members

    def extract(self, member, output, max_member=16 * 1024 * 1024):
        if member["flags"] & 1:
            raise ValueError("Encrypted ZIP member unsupported")
        if max(member["compressed_size"], member["uncompressed_size"]) > max_member:
            raise ValueError("Member exceeds the small-file extraction limit")
        name = PurePosixPath(member["name"])
        if name.is_absolute() or ".." in name.parts or "\\" in member["name"]:
            raise ValueError("Unsafe ZIP path")
        offset = member["local_header_offset"]
        header = self.read_range(offset, 30)
        if header[:4] != b"PK\x03\x04":
            raise ValueError("Local ZIP header signature mismatch")
        name_size, extra_size = struct.unpack_from("<HH", header, 26)
        compressed = self.read_range(offset + 30 + name_size + extra_size, member["compressed_size"])
        if member["compression"] == 0:
            data = compressed
        elif member["compression"] == 8:
            inflater = zlib.decompressobj(-15)
            data = inflater.decompress(compressed, member["uncompressed_size"] + 1)
            if not inflater.eof or inflater.unconsumed_tail or inflater.unused_data:
                raise ValueError("Invalid deflate stream")
        else:
            raise ValueError(f"Compression method {member['compression']} unsupported")
        if len(data) != member["uncompressed_size"] or f"{zlib.crc32(data) & 0xffffffff:08x}" != member["crc32"]:
            raise ValueError("ZIP member CRC or size check failed")
        target = output.joinpath(*name.parts)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        return {"member": member["name"], "output": str(target), "bytes": len(data),
                "sha256": hashlib.sha256(data).hexdigest(), "crc32_verified": True}


def json_value(value):
    if isinstance(value, bytes):
        return {"base64": base64.b64encode(value).decode()}
    if isinstance(value, dict):
        return {key: json_value(item) for key, item in value.items()}
    if isinstance(value, list):
        return [json_value(item) for item in value]
    if isinstance(value, dt.datetime):
        return value.isoformat()
    return value


def manifest_summary(path):
    document = plistlib.loads(path.read_bytes())
    identities = []
    for identity in document.get("BuildIdentities", []):
        identities.append({"Info": identity.get("Info"), "ApBoardID": identity.get("ApBoardID"),
                           "ApChipID": identity.get("ApChipID"),
                           "components": {key: {"Info": item.get("Info"), "Digest": item.get("Digest")}
                                          for key, item in identity.get("Manifest", {}).items()}})
    return json_value({"status": "PUBLIC_FIRMWARE_SAMPLE_NOT_VERIFIED_USER_BUILD",
                       "ProductBuildVersion": document.get("ProductBuildVersion"),
                       "ProductVersion": document.get("ProductVersion"),
                       "SupportedProductTypes": document.get("SupportedProductTypes"), "BuildIdentities": identities})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url")
    parser.add_argument("--size", type=int)
    parser.add_argument("--device")
    parser.add_argument("--build")
    parser.add_argument("--metadata", type=Path, default=BASE / "firmware-summary.json")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--member", action="append", default=[])
    parser.add_argument("--pattern", help="Extract matching small ZIP members, not files inside an APFS/AEA image")
    parser.add_argument("--max-total-mib", type=int, default=32)
    args = parser.parse_args()
    advertised = None
    if not args.url:
        if not args.device or not args.build:
            parser.error("Supply an explicit --url or both --device and --build; no default target build")
        rows = json.loads(args.metadata.read_bytes())["firmwares"]
        advertised = next(row for row in rows if row["device"] == args.device and row["buildid"] == args.build)
        args.url, args.size = advertised["url"], advertised["filesize"]
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    remote = RemoteZip(args.url, args.size, args.max_total_mib * 1024 * 1024)
    result = {"status": "STARTED", "user_installed_build_known": False, "source_url": args.url,
              "advertised_metadata": advertised, "whole_ipsw_hash_verified": False, "extractions": []}
    try:
        members = remote.directory()
        (out / "archive.members.json").write_text(json.dumps(members, indent=2), encoding="utf-8")
        selected = [member for member in members if member["name"] in args.member or
                    (args.pattern and re.search(args.pattern, member["name"]))]
        missing = set(args.member) - {member["name"] for member in selected}
        if missing:
            raise ValueError("ZIP member not found: " + ", ".join(sorted(missing)))
        for member in selected:
            extraction = remote.extract(member, out)
            result["extractions"].append(extraction)
            if PurePosixPath(member["name"]).name == "BuildManifest.plist":
                summary = manifest_summary(Path(extraction["output"]))
                (out / "BuildManifest.summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
                result["manifest_build"] = summary["ProductBuildVersion"]
                result["manifest_supported_products"] = summary["SupportedProductTypes"]
        result.update(status="REMOTE_ZIP_DIRECTORY_AND_REQUESTED_SMALL_MEMBERS_VERIFIED", member_count=len(members))
    except Exception as error:
        result.update(status="FAILED_NO_FULL_DOWNLOAD_FALLBACK", error=str(error))
        raise
    finally:
        result.update(http_bytes_read=remote.total, http_requests=remote.requests)
        (out / "evidence-receipt.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
        print(json.dumps({key: value for key, value in result.items() if key != "http_requests"}, indent=2))


if __name__ == "__main__":
    main()
