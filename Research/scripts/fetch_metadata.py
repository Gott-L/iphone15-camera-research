#!/usr/bin/env python3
"""Fetch public IPSW indexes, not firmware images. Standard-library-only, device-free."""
import argparse
import concurrent.futures
import csv
import datetime as dt
import hashlib
import json
from pathlib import Path
import urllib.request

DEVICES = ("iPhone15,4", "iPhone17,3", "iPhone17,5")
BASE = Path(__file__).resolve().parent


def fetch(url, path):
    request = urllib.request.Request(url, headers={"User-Agent": "ReadOnly-IPSW-Research/1.0", "Accept": "application/json"})
    with urllib.request.urlopen(request, timeout=40) as response:
        data = response.read(16 * 1024 * 1024 + 1)
        if len(data) > 16 * 1024 * 1024:
            raise ValueError("Metadata response exceeds the 16 MiB limit")
        receipt = {"url": url, "final_url": response.url, "status": response.status,
                   "headers": dict(response.headers), "bytes": len(data),
                   "sha256": hashlib.sha256(data).hexdigest(),
                   "fetched_at_utc": dt.datetime.now(dt.timezone.utc).isoformat()}
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return json.loads(data), receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=BASE)
    args = parser.parse_args()
    out = args.output.resolve()
    raw = out / "raw"
    raw.mkdir(parents=True, exist_ok=True)
    requests = [(device, f"https://api.ipsw.me/v4/device/{device}?type=ipsw", raw / f"device-{device}.json") for device in DEVICES]
    requests.append(("ipsw-release", "https://api.github.com/repos/blacktop/ipsw/releases/latest", raw / "github-ipsw-release-latest.json"))
    indexes, receipts = {}, []
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        pending = {pool.submit(fetch, url, path): key for key, url, path in requests}
        for future in concurrent.futures.as_completed(pending):
            key = pending[future]
            indexes[key], receipt = future.result()
            receipt["key"] = key
            receipts.append(receipt)
    rows = []
    for device in DEVICES:
        entry = indexes[device]
        for fw in entry["firmwares"]:
            rows.append({"device": device, "device_name": entry.get("name"),
                         "boardconfig": entry.get("boardconfig"), "platform": entry.get("platform"),
                         **{key: fw.get(key) for key in ("version", "buildid", "signed", "releasedate", "uploaddate", "filesize", "sha1sum", "sha256sum", "url")},
                         "metadata_source": f"https://api.ipsw.me/v4/device/{device}?type=ipsw",
                         "whole_ipsw_hash_verified": False})
    by_device = {device: {fw["buildid"]: fw for fw in rows if fw["device"] == device} for device in DEVICES}
    common = set.intersection(*(set(entries) for entries in by_device.values()))
    common_builds = [{"buildid": build,
                      "version": by_device[DEVICES[0]][build]["version"],
                      "all_signed_at_fetch": all(by_device[d][build]["signed"] for d in DEVICES),
                      "releasedate": by_device[DEVICES[0]][build]["releasedate"],
                      "firmwares": [by_device[d][build] for d in DEVICES]} for build in common]
    common_builds.sort(key=lambda x: x["releasedate"] or "", reverse=True)
    summary = {
        "status": "METADATA_FETCHED; USER_INSTALLED_BUILD_UNKNOWN; NO_FULL_IPSW_DOWNLOADED",
        "index_provenance": "IPSW.me is a third-party index. Firmware URLs point to Apple CDN; BuildManifest verification is separate.",
        "devices": [{key: indexes[device].get(key) for key in ("name", "identifier", "boardconfig", "platform", "cpid", "bdid")} for device in DEVICES],
        "latest_common_signed_public_candidate": next((entry for entry in common_builds if entry["all_signed_at_fetch"]), None),
        "firmwares": rows,
    }
    (out / "firmware-summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
    (out / "common-builds.json").write_text(json.dumps(common_builds, ensure_ascii=False, indent=2), encoding="utf-8")
    (out / "fetch-log.json").write_text(json.dumps(receipts, ensure_ascii=False, indent=2), encoding="utf-8")
    with (out / "firmware-table.csv").open("w", newline="", encoding="utf-8-sig") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    print(json.dumps({"status": summary["status"], "devices": summary["devices"], "firmware_rows": len(rows),
                      "common_build_count": len(common_builds),
                      "public_candidate_build": (summary["latest_common_signed_public_candidate"] or {}).get("buildid"),
                      "tool_release": indexes["ipsw-release"]["tag_name"]}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
