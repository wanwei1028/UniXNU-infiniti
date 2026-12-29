#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check the public PLK110 source layers, pinned inputs and device tree."""
import argparse
import fnmatch
import json
from pathlib import Path
import subprocess
import tempfile
import tomllib

BASE = "71222d64edd2abc26488368adf49898a08c5b0ed"
PROFILE = "ios-27.0.1-24A446"
BOARD = Path(__file__).resolve().parents[1]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def git(path, *args):
    return subprocess.check_output(["git", "-C", str(path), *args], text=True).strip()


def validate(status):
    data = json.loads(status.read_text())
    profiles = {k: Path(v).resolve() for k, v in data["profiles"].items()}
    framework = profiles["arch"].parents[2]
    require(git(framework, "rev-parse", "HEAD") == BASE, "Unexpected framework revision")
    require(data["configured"] and data["configuration"] == "infiniti_ios27_defconfig",
            "Select infiniti_ios27_defconfig")
    require(profiles["device"] == BOARD and profiles["os"] == BOARD / "os-profiles" / PROFILE,
            "Use this device and its full iPhone OS profile name")
    require(profiles["arch"].name == "arm64e", "Expected arm64e")
    require((Path(data["output"]) / "tree/kits/infiniti/Kit.toml").is_file(),
            "Assemble the source tree first")
    pins = tomllib.loads((BOARD / "unixnu.lock").read_text())["source"]
    feed = tomllib.loads((BOARD / "feeds.toml").read_text())["source"][0]
    require(feed["name"] == "sm8850" and feed["commit"] == pins["sm8850"]["commit"],
            "The SoC feed and source lock differ")
    deps = {item["id"] for item in data["components"]}
    seen, used = set(), set()
    for module in data["modules"]:
        name = module["name"]
        require(not module["local"], f"{name} uses a local override")
        if module["origin"] == "git":
            used.add(name)
            target = pins[name]["commit"]
            require(module["revision"] == target == module["pin"], f"{name} revision drift")
            require(git(module["path"], "rev-parse", "HEAD") == target, f"{name} checkout drift")
            if name == "sm8850":
                require(module["repository"] == feed["git"] and Path(module["path"]).resolve() == profiles["soc"],
                        "Unexpected SoC checkout")
        if name in deps and module["kind"] in ("kit", "driver"):
            source = Path(module["path"]).resolve()
            rel = source.relative_to(framework)
            ref = git(framework, "rev-parse", f"HEAD:{rel.as_posix()}")
            require(module["origin"] == "base" and module["revision"] == ref == git(source, "rev-parse", "HEAD"),
                    f"{name} differs from the selected framework gitlink")
            seen.add(name)
    require(used == set(pins) and seen == deps, "Unresolved or stale source pin")
    record = tomllib.loads((BOARD / "porting.toml").read_text())
    patterns = [p for a in record["area"] for p in a["paths"]]
    for path in git(BOARD, "ls-files", "-z").split("\0"):
        if not path or path == "porting.toml" or path.endswith((".md", ".rst")):
            continue
        require(any(fnmatch.fnmatchcase(path, p) for p in patterns), f"No porting area for {path}")
    for area in record["area"]:
        for evidence in area.get("evidence", []):
            ref = evidence["reference"]
            require(ref.startswith("https://") or (BOARD / ref).is_file(), f"Missing evidence {ref}")
    order = [Path(p) for p in data["patch_order"]]
    require(len(order) == len(set(order)) and all(p.is_file() for p in order), "Invalid patch paths")
    with tempfile.TemporaryDirectory(prefix="infiniti-dts-") as tmp:
        subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-i", profiles["soc"] / "dts",
                        "-o", Path(tmp) / "infiniti.dtb", BOARD / "dts/infiniti.dts"], check=True)
    print(f"Verified {len(used)} feeds, {len(seen)} component gitlinks, {len(order)} patch paths and the PLK110 DTS.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("status", type=Path, help="JSON from unixnu status --json")
    validate(parser.parse_args().status)
