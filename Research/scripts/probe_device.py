"""Bounded, read-only USB/lockdown identity probe. Never mounts or installs anything.

Default uses existing pairing only. --pair permits the specifically requested Trust pairing
setup, not developer-mode changes, software installation, image import or filesystem writes.
Pairing secrets are kept outside deliverables and are never included in the JSON report.
"""
from __future__ import annotations
import argparse
import asyncio
import hashlib
import importlib.metadata
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

from pymobiledevice3.usbmux import list_devices
from pymobiledevice3.lockdown import create_using_usbmux

BASE = Path(__file__).resolve().parent
KEYS = ("ProductType", "ProductVersion", "BuildVersion", "HardwareModel", "CPUArchitecture", "DeviceClass")


async def probe(allow_pair: bool) -> dict:
    result = {"observed_at_utc": datetime.now(timezone.utc).isoformat(),
              "tool": {"pymobiledevice3": importlib.metadata.version("pymobiledevice3")},
              "pairing_requested": allow_pair, "phone_mutations": [], "devices": []}
    try:
        devices = await asyncio.wait_for(list_devices(), timeout=12)
    except Exception as error:
        result["usbmux_error"] = {"type": type(error).__name__, "message": str(error)}
        return result
    result["usbmux_device_count"] = len(devices)
    usb = [device for device in devices if device.connection_type == "USB"]
    if len(usb) != 1:
        result["next_step"] = "Need exactly one connected USB iPhone before selecting a target."
        return result
    device = usb[0]
    identity = {"identifier_sha256_prefix": hashlib.sha256(device.serial.encode()).hexdigest()[:12],
                "transport": device.connection_type}
    result["devices"].append(identity)
    client = None
    try:
        client = await asyncio.wait_for(create_using_usbmux(
            serial=device.serial, connection_type="USB", autopair=allow_pair,
            pair_timeout=25, pairing_records_cache_folder=BASE / "tools" / "pair-records"
        ), timeout=35)
        identity["paired"] = client.paired
        for key in KEYS:
            try:
                identity[key] = await asyncio.wait_for(client.get_value(key=key), timeout=5)
            except Exception as error:
                identity[key] = {"unavailable": type(error).__name__}
        try:
            identity["developer_mode_lockdown_value"] = await asyncio.wait_for(
                client.get_value(domain="com.apple.security.mac.amfi", key="DeveloperModeStatus"), timeout=5)
        except Exception as error:
            identity["developer_mode_lockdown_value"] = {"unavailable": type(error).__name__}
        identity["developer_service_probe"] = "Not started: no developer image or device setting changes authorized."
    except Exception as error:
        # Errors can contain a serial; redact it from the shareable evidence.
        identity["lockdown_error"] = {"type": type(error).__name__, "message": str(error).replace(device.serial, "[device]")}
    finally:
        if client is not None:
            await client.close()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", action="store_true")
    parser.add_argument("--out", type=Path, default=BASE / "logs" / "device-probe.json")
    args = parser.parse_args()
    if sys.platform == "win32":
        asyncio.set_event_loop_policy(asyncio.WindowsSelectorEventLoopPolicy())
    try:
        result = asyncio.run(asyncio.wait_for(probe(args.pair), timeout=75))
    except Exception as error:
        result = {"probe_error": {"type": type(error).__name__, "message": str(error)}}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
