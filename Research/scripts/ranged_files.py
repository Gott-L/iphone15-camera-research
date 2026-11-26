#!/usr/bin/env python3
"""Run ipsw's range-only APFS reader through a byte-preserving loopback header shim.

Apple's CDN supports measured 206 requests but omits/rejects the HEAD capability probe used
by partialzip. The shim advertises only the range behavior it has first tested. It refuses
whole-file GETs, enforces a total-byte budget, binds only 127.0.0.1, and stops with the CLI.
Firmware content is never changed. This script does not mount images or contact a device.
"""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import subprocess
import threading
import time
import urllib.parse

from remote_zip import RemoteZip

BASE = Path(__file__).resolve().parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--pattern", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--ranged-dmg", choices=("fs", "sys", "app", "exc"), default="fs")
    parser.add_argument("--max-total-mib", type=int, default=128)
    parser.add_argument("--timeout", type=int, default=240)
    parser.add_argument("--ipsw", type=Path, default=BASE / "tools/ipsw-3.1.752-windows-x86_64/ipsw.exe")
    args = parser.parse_args()
    rows = json.loads((BASE / "firmware-summary.json").read_bytes())["firmwares"]
    firmware = next(row for row in rows if row["device"] == args.device and row["buildid"] == args.build)
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    remote = RemoteZip(firmware["url"], firmware["filesize"], args.max_total_mib * 1024 * 1024)
    remote.read_range(firmware["filesize"] - 1, 1)  # Verified, not assumed, 206 capability.
    original_headers = remote.requests[-1]["headers"]
    etag = next((value for name, value in original_headers.items() if name.lower() == "etag"), None)
    modified = next((value for name, value in original_headers.items() if name.lower() == "last-modified"), None)
    if not etag or etag.startswith("W/"):
        raise ValueError("No strong origin ETag; cannot truthfully satisfy the CLI validator")
    lock = threading.Lock()
    route = "/" + urllib.parse.urlsplit(firmware["url"]).path.rsplit("/", 1)[-1]
    events = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_HEAD(self):
            if urllib.parse.urlsplit(self.path).path != route:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(remote.size))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Type", "application/zip")
            self.send_header("ETag", etag)
            if modified:
                self.send_header("Last-Modified", modified)
            self.end_headers()
            events.append({"method": "HEAD", "status": 200, "basis": "Apple 206 preflight + known ZIP length"})

        def do_GET(self):
            range_header = self.headers.get("Range", "")
            events.append({"method": "GET_REQUEST", "range": range_header})
            match = re.fullmatch(r"bytes=(\d*)-(\d*)", range_header)
            if urllib.parse.urlsplit(self.path).path != route or not match:
                self.send_error(405, "Only exact single-range GETs are allowed")
                events.append({"method": "GET", "status": 405, "range": self.headers.get("Range")})
                return
            if not match[1] and match[2]:
                start = max(0, remote.size - int(match[2]))
                end = remote.size - 1
            elif match[1]:
                start = int(match[1])
                # RFC 9110 allows an end beyond EOF; it is clipped to the representation.
                end = min(int(match[2]), remote.size - 1) if match[2] else remote.size - 1
            else:
                self.send_error(416)
                return
            length = end - start + 1
            if length < 1 or length > 64 * 1024 * 1024 or end >= remote.size:
                self.send_error(416, "Range exceeds per-request bound")
                events.append({"range": range_header, "status": 416, "resolved_length": length})
                return
            try:
                with lock:
                    data = remote.read_range(start, length)
                self.send_response(206)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Content-Range", f"bytes {start}-{end}/{remote.size}")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("ETag", etag)
                if modified:
                    self.send_header("Last-Modified", modified)
                self.end_headers()
                self.wfile.write(data)
                events.append({"range": f"bytes={start}-{end}", "bytes": len(data), "status": 206})
                print(f"served {start}-{end}: {len(data)} bytes; total {remote.total}", flush=True)
            except Exception as error:
                events.append({"range": self.headers.get("Range"), "error": str(error)})
                self.send_error(502, "Range relay failed; no whole-file fallback")

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    local_url = f"http://127.0.0.1:{server.server_port}{route}"
    command = [str(args.ipsw.resolve()), "--no-color", "extract", "--remote", "--files", "--ranged",
               "--device", args.device, "--ranged-dmg", args.ranged_dmg, "--pattern", args.pattern,
               "--json", "--json-format", "artifacts", "--output", str(out / "artifacts"), local_url]
    receipt = {"status": "STARTED_PUBLIC_SAMPLE", "user_installed_build_known": False,
               "source_url": firmware["url"], "device": args.device, "build": args.build,
               "firmware_version": firmware["version"], "command": command,
               "range_byte_limit": remote.max_total, "whole_ipsw_hash_verified": False,
               "header_shim_used": True, "content_modified_by_shim": False}
    started = time.monotonic()
    try:
        with (out / "ipsw-transcript.txt").open("wb") as transcript:
            completed = subprocess.run(command, stdout=transcript, stderr=subprocess.STDOUT, timeout=args.timeout)
        receipt.update(exit_code=completed.returncode, status="CLI_COMPLETED" if completed.returncode == 0 else "CLI_FAILED")
    except subprocess.TimeoutExpired:
        receipt.update(status="CLI_TIMEOUT_TERMINATED", timeout_seconds=args.timeout)
    finally:
        server.shutdown()
        server.server_close()
        receipt.update(elapsed_seconds=round(time.monotonic() - started, 3), http_bytes_read=remote.total,
                       proxy_events=events, origin_requests=remote.requests)
        artifacts = []
        for file in (out / "artifacts").rglob("*") if (out / "artifacts").exists() else []:
            if file.is_file():
                digest = hashlib.sha256()
                with file.open("rb") as stream:
                    while chunk := stream.read(1024 * 1024):
                        digest.update(chunk)
                artifacts.append({"path": str(file.relative_to(out)), "bytes": file.stat().st_size, "sha256": digest.hexdigest()})
        receipt["local_artifacts"] = artifacts
        (out / "ranged-receipt.json").write_text(json.dumps(receipt, indent=2), encoding="utf-8")
        print(json.dumps({key: value for key, value in receipt.items() if key not in {"origin_requests", "proxy_events"}}, indent=2))


if __name__ == "__main__":
    main()
