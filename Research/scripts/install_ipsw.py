#!/usr/bin/env python3
"""Download one official portable CLI asset, validate its release digest, unpack locally."""
import argparse
import datetime as dt
import hashlib
import json
from pathlib import Path, PurePosixPath
import urllib.request
import zipfile

BASE = Path(__file__).resolve().parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release-json", type=Path, default=BASE / "raw/github-ipsw-release-latest.json")
    args = parser.parse_args()
    release = json.loads(args.release_json.read_bytes())
    version = release["tag_name"].removeprefix("v")
    name = f"ipsw_{version}_windows_x86_64.zip"
    asset = next(asset for asset in release["assets"] if asset["name"] == name)
    if not asset.get("digest", "").startswith("sha256:"):
        raise ValueError("No GitHub release SHA256 digest; do not run unverified tool")
    tools = BASE / "tools"
    tools.mkdir(exist_ok=True)
    archive = tools / name
    request = urllib.request.Request(asset["browser_download_url"], headers={"User-Agent": "ReadOnly-IPSW-Research/1.0"})
    digest, total = hashlib.sha256(), 0
    with urllib.request.urlopen(request, timeout=40) as response, archive.open("wb") as target:
        while block := response.read(1024 * 1024):
            total += len(block)
            if total > 64 * 1024 * 1024:
                raise ValueError("Tool download exceeds 64 MiB guard")
            digest.update(block)
            target.write(block)
    actual = "sha256:" + digest.hexdigest()
    if actual != asset["digest"] or total != asset["size"]:
        raise ValueError("Asset integrity check failed; do not execute")
    destination = tools / ("ipsw-" + version + "-windows-x86_64")
    destination.mkdir(exist_ok=True)
    with zipfile.ZipFile(archive) as bundle:
        for info in bundle.infolist():
            member = PurePosixPath(info.filename)
            if member.is_absolute() or ".." in member.parts or "\\" in info.filename:
                raise ValueError("Unsafe archive member")
        bundle.extractall(destination)
    receipt = {"status": "DOWNLOADED_AND_SHA256_VERIFIED_NOT_YET_EXECUTED", "release": release["tag_name"],
               "release_url": release["html_url"], "asset_url": asset["browser_download_url"],
               "bytes": total, "expected_digest": asset["digest"], "actual_digest": actual,
               "tool_directory": str(destination.relative_to(BASE)),
               "at_utc": dt.datetime.now(dt.timezone.utc).isoformat()}
    (tools / "install-receipt.json").write_text(json.dumps(receipt, indent=2), encoding="utf-8")
    print(json.dumps(receipt, indent=2))


if __name__ == "__main__":
    main()
