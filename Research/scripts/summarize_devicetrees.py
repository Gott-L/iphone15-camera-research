#!/usr/bin/env python3
"""Summarize ISP/camera hardware nodes; these are not proof of SmartStyles support."""
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1]).resolve()
devices = {"iPhone15,4": "d37ap", "iPhone17,3": "d47ap", "iPhone17,5": "v59ap"}
result = {"status": "PUBLIC_DEVICE_TREE_NODES_PARSED_BY_OFFICIAL_IPSW_CLI", "user_build_known": False,
          "photographic_style_capability_proven": False, "devices": {}}
for device, board in devices.items():
    source = root / device / f"DeviceTree.{board}.json"
    document = json.loads(source.read_text(encoding="utf-8-sig"))
    tree = document["device-tree"]
    found = []

    def visit(node, path, name):
        compatible = node.get("compatible", [])
        match_text = name + " " + json.dumps(compatible)
        if re.search(r"(?:^|[\s,/-])isp(?:$|[\s,/@-])|camera|csi(?:$|[0-9-])|cam[0-9]", match_text, re.I):
            found.append({"path": path, "properties": {key: value for key, value in node.items() if key != "children"},
                          "direct_child_names": [key for child in node.get("children", []) for key in child]})
        for child in node.get("children", []):
            for child_name, content in child.items():
                visit(content, path.rstrip("/") + "/" + child_name, child_name)

    visit(tree, "/", "device-tree")
    result["devices"][device] = {"source": str(source), "model": tree.get("model"),
                                "compatible": tree.get("compatible"), "target_type": tree.get("target-type"),
                                "device_tree_tag": tree.get("device-tree-tag"), "camera_isp_nodes": found}
camera_properties = {device: {key: value for node in entry["camera_isp_nodes"] if node["path"] == "/product/camera"
                             for key, value in node["properties"].items() if key != "AAPL,phandle"}
                     for device, entry in result["devices"].items()}
all_keys = sorted(set().union(*(set(value) for value in camera_properties.values())))
result["product_camera_comparison"] = {
    "excluded_key": "AAPL,phandle (node handle, not camera capability)",
    "d37_d47_equal_after_excluding_handle": camera_properties["iPhone15,4"] == camera_properties["iPhone17,3"],
    "differences_all_three": {key: {device: values.get(key, "<ABSENT>") for device, values in camera_properties.items()}
                              for key in all_keys if len({json.dumps(values.get(key, "<ABSENT>"), sort_keys=True)
                                                        for values in camera_properties.values()}) > 1},
    "interpretation": "Coarse declarations only; cannot prove SmartStyles presence or successful runtime pipeline enablement"
}
(root / "devicetree-camera-isp-summary.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
print(json.dumps({device: {"model": entry["model"], "nodes": [{"path": node["path"],
                     "compatible": node["properties"].get("compatible"),
                     "iop_name": node["properties"].get("iop-name"),
                     "firmware_name": node["properties"].get("firmware-name")} for node in entry["camera_isp_nodes"]]}
                  for device, entry in result["devices"].items()}, indent=2))
