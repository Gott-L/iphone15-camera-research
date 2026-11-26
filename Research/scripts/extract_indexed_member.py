#!/usr/bin/env python3
"""Fetch named small ZIP members using already-recorded public central-directory offsets."""
import argparse
import hashlib
import json
from pathlib import Path
from remote_zip import BASE, RemoteZip


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--member", action="append", required=True)
    parser.add_argument("--max-member-mib", type=int, default=16)
    args = parser.parse_args()
    folder = BASE / "samples" / args.build / args.device
    members = {member["name"]: member for member in json.loads((folder / "archive.members.json").read_bytes())}
    rows = json.loads((BASE / "firmware-summary.json").read_bytes())["firmwares"]
    source = next(row for row in rows if row["device"] == args.device and row["buildid"] == args.build)
    remote = RemoteZip(source["url"], source["filesize"], 64 * 1024 * 1024)
    receipt = {"status": "STARTED", "device": args.device, "build": args.build,
               "user_installed_build_known": False, "source_url": source["url"], "extractions": []}
    try:
        for name in args.member:
            receipt["extractions"].append(remote.extract(members[name], folder, args.max_member_mib * 1024 * 1024))
        receipt["status"] = "REQUESTED_MEMBERS_EXTRACTED_AND_CRC_VERIFIED"
    except Exception as error:
        receipt.update(status="FAILED_NO_FULL_DOWNLOAD_FALLBACK", error=str(error))
        raise
    finally:
        receipt.update(http_bytes_read=remote.total, http_requests=remote.requests)
        key = hashlib.sha256("\n".join(args.member).encode()).hexdigest()[:12]
        output = folder / f"indexed-member-{key}-receipt.json"
        output.write_text(json.dumps(receipt, indent=2), encoding="utf-8")
        print(json.dumps({key: value for key, value in receipt.items() if key != "http_requests"}, indent=2))


if __name__ == "__main__":
    main()
