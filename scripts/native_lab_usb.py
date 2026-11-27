#!/usr/bin/env python3
"""Restricted USB diagnostic commands for the Palette prototype (pymobiledevice3 11.64).

No launch, other-app access, photo writes, system writes or arbitrary API dispatch.
Open build 6 or later manually, enter the native camera lab and leave the phone unlocked.
"""
import argparse
import asyncio
import json
from pathlib import Path
import sys
import uuid

ACTIONS = ("inspect", "hardware", "openBaseline", "openStyles", "snapshot",
           "sessionOn", "sessionOff", "showStylePicker", "close", "styleState",
           "styleFormats", "syncStyles", "traceStylesOn", "traceStylesOff")


async def main(args):
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.installation_proxy import InstallationProxyService
    from pymobiledevice3.services.house_arrest import HouseArrestService
    client = await create_using_usbmux(autopair=False, connection_type="USB",
                                      pairing_records_cache_folder=args.pair_records)
    try:
        async with InstallationProxyService(client) as proxy:
            apps = await proxy.lookup({"ApplicationType": "User", "ReturnAttributes": [
                "CFBundleIdentifier", "CFBundleVersion"]}) or {}
        matching = {key: value for key, value in apps.items()
                    if key == "local.palettecamera.prototype" or key.startswith("local.palettecamera.prototype.")}
        if len(matching) != 1:
            raise RuntimeError("Expected exactly one installed Palette prototype")
        bundle, info = next(iter(matching.items()))
        if int(info.get("CFBundleVersion", "0")) < 6:
            raise RuntimeError("USB commands require build 6 or later")
        if args.action in ("styleState", "styleFormats", "syncStyles", "traceStylesOn", "traceStylesOff") and int(info.get("CFBundleVersion", "0")) < 7:
            raise RuntimeError("Style pipeline commands require build 7 or later")
        async with await HouseArrestService.create(client, bundle, documents_only=True) as house:
            root = None
            for candidate in ("/Documents/NativeCameraLab", "/NativeCameraLab"):
                if await house.exists(candidate):
                    root = candidate
                    break
            if not root:
                raise RuntimeError("Open the native camera lab manually before sending commands")
            if args.action:
                command = {"id": str(uuid.uuid4()), "action": args.action}
                staging = root + "/command.pending"
                await house.set_file_contents(staging, json.dumps(command).encode("utf-8"))
                await house.rename(staging, root + "/command.json")
                print(json.dumps({"command": command, "status": "written; execution not yet established"}))
                await asyncio.sleep(args.wait)
            args.output.mkdir(parents=True, exist_ok=True)
            names = [name for name in await house.listdir(root)
                     if name.endswith(".json") and name != "command.json" and "/" not in name and "\\" not in name]
            if len(names) > 1000:
                raise RuntimeError("Diagnostic log count exceeds bounded collection limit")
            records = []
            for name in names:
                stat = await house.stat(root + "/" + name)
                records.append((str(stat.get("st_mtime")), name, int(stat["st_size"])))
            for _, name, size in sorted(records)[-1000:]:
                if size > 1024 * 1024:
                    raise RuntimeError("Unexpected diagnostic log larger than 1 MiB")
                data = await house.get_file_contents(root + "/" + name)
                report = json.loads(data)
                local = args.output / name
                if local.exists() and local.read_bytes() == data:
                    continue
                local.write_bytes(data)
                # Keep console compact; complete evidence stays local.
                print(json.dumps({"file": name, "stage": report.get("stage"),
                                  "timestamp": report.get("timestamp"),
                                  "commandID": report.get("commandID"), "result": report.get("result")}))
    finally:
        await client.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", nargs="?", choices=ACTIONS)
    parser.add_argument("--pair-records", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--wait", type=float, default=3)
    args = parser.parse_args()
    if not 0 <= args.wait <= 12:
        parser.error("wait must be 0..12 seconds")
    if sys.platform == "win32":
        asyncio.set_event_loop_policy(asyncio.WindowsSelectorEventLoopPolicy())
    asyncio.run(asyncio.wait_for(main(args), 55))
