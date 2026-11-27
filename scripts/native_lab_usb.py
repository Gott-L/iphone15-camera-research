#!/usr/bin/env python3
"""Restricted USB diagnostic commands for the Palette prototype (pymobiledevice3 11.64).

No launch, other-app access, photo writes, system writes or arbitrary API dispatch.
Open build 6 or later manually, enter the native camera lab and leave the phone unlocked.
"""
import argparse
import asyncio
import json
import math
from pathlib import Path
import re
import sys
import uuid

ACTIONS = ("inspect", "hardware", "openBaseline", "openStyles", "snapshot",
           "sessionOn", "sessionOff", "showStylePicker", "close", "styleState",
           "styleFormats", "syncStyles", "traceStylesOn", "traceStylesOff", "softwareInspect", "softwareProbe",
           "softwareOpen", "softwareLive", "softwareStyle", "softwareStop", "nativeProcessorProbe", "nativeProcessorPrepare", "nativeInputProbe", "nativeRenderProbe")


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
        if args.action and args.action.startswith("software") and int(info.get("CFBundleVersion", "0")) < 8:
            raise RuntimeError("Software renderer commands require build 8 or later")
        if args.action == "nativeProcessorProbe" and int(info.get("CFBundleVersion", "0")) < 10:
            raise RuntimeError("Native Smart Styles processor probe requires build 10 or later")
        if args.action == "nativeProcessorPrepare" and int(info.get("CFBundleVersion", "0")) < 12:
            raise RuntimeError("Native preparation probe requires build 12 or later")
        if args.action == "nativeInputProbe" and int(info.get("CFBundleVersion", "0")) < 13:
            raise RuntimeError("Native reference input probe requires build 13 or later")
        if args.action == "nativeRenderProbe" and int(info.get("CFBundleVersion", "0")) < 14:
            raise RuntimeError("Native pixel rendering probe requires build 14 or later")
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
                for key in ("engine", "cast", "tone", "color", "intensity"):
                    if getattr(args, key) is not None:
                        command[key] = str(getattr(args, key))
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
            if args.synthetic:
                synthetic_root = root.rsplit("/", 1)[0] + "/SoftwareRendererLab"
                if await house.exists(synthetic_root):
                    runs = [name for name in await house.listdir(synthetic_root)
                            if re.fullmatch(r"[0-9A-Fa-f-]{36}", name)]
                    if len(runs) > 100:
                        raise RuntimeError("Synthetic run count exceeds bounded collection limit")
                    for run_id in runs:
                        local_root = args.output / "SoftwareRendererLab" / run_id
                        local_root.mkdir(parents=True, exist_ok=True)
                        for name in ("report.json", "synthetic-0.png", "synthetic-1.png", "synthetic-2.png", "synthetic-3.png"):
                            remote = synthetic_root + "/" + run_id + "/" + name
                            if not await house.exists(remote):
                                continue
                            if int((await house.stat(remote))["st_size"]) > 2 * 1024 * 1024:
                                raise RuntimeError("Unexpected synthetic file size")
                            data = await house.get_file_contents(remote)
                            if name.endswith(".png") and not data.startswith(b"\x89PNG\r\n\x1a\n"):
                                raise RuntimeError("Invalid synthetic PNG")
                            if name.endswith(".json"):
                                json.loads(data)
                            (local_root / name).write_bytes(data)
                        print(json.dumps({"syntheticRun": run_id, "local": str(local_root)}))
            if args.native_render:
                render_root = root.rsplit("/", 1)[0] + "/NativeRenderLab"
                if await house.exists(render_root):
                    runs = [name for name in await house.listdir(render_root)
                            if re.fullmatch(r"[0-9A-Fa-f-]{36}", name)]
                    if len(runs) > 20:
                        raise RuntimeError("Native render run count exceeds bounded collection limit")
                    allowed = ["original.png"] + [f"{variant}-{kind}-{i}.png"
                        for variant in ("storedLinear", "appleLogInverse")
                        for kind in ("target", "engine") for i in range(3)]
                    for run_id in runs:
                        local_root = args.output / "NativeRenderLab" / run_id
                        local_root.mkdir(parents=True, exist_ok=True)
                        for name in allowed:
                            remote = render_root + "/" + run_id + "/" + name
                            if not await house.exists(remote):
                                continue
                            if int((await house.stat(remote))["st_size"]) > 8 * 1024 * 1024:
                                raise RuntimeError("Unexpected native PNG larger than 8 MiB")
                            data = await house.get_file_contents(remote)
                            if not data.startswith(b"\x89PNG\r\n\x1a\n"):
                                raise RuntimeError("Invalid native output PNG")
                            (local_root / name).write_bytes(data)
                        print(json.dumps({"nativeRenderRun": run_id, "local": str(local_root)}))
    finally:
        await client.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", nargs="?", choices=ACTIONS)
    parser.add_argument("--pair-records", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--wait", type=float, default=3)
    parser.add_argument("--engine", choices=("proxy", "prior"))
    parser.add_argument("--cast", choices=("Standard", "WarmAuthentic", "GoldWarm", "Cool", "Colorful", "StarkBW", "LongGray", "Earthy", "Neutral"))
    parser.add_argument("--tone", type=float)
    parser.add_argument("--color", type=float)
    parser.add_argument("--intensity", type=float)
    parser.add_argument("--synthetic", action="store_true", help="Collect only generated color-chart reports/PNGs, never live camera images")
    parser.add_argument("--native-render", action="store_true", help="Collect only fixed-reference diagnostic PNGs from NativeRenderLab, never camera captures")
    args = parser.parse_args()
    if not 0 <= args.wait <= 12:
        parser.error("wait must be 0..12 seconds")
    for name in ("tone", "color", "intensity"):
        value = getattr(args, name)
        if value is not None and (not math.isfinite(value) or not (0 if name == "intensity" else -1) <= value <= 1):
            parser.error(name + " must be finite and in the permitted range")
    if sys.platform == "win32":
        asyncio.set_event_loop_policy(asyncio.WindowsSelectorEventLoopPolicy())
    asyncio.run(asyncio.wait_for(main(args), 55))
