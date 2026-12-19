#!/usr/bin/env python3
"""Brings kernels.json in line with the kernels WSL releases ship.

Supported are the kernels of every full WSL release whose kernel is at least
MIN_KERNEL, plus the kernel of the newest release if that is a pre-release.
Older pre-releases do not count. For a new kernel the script takes both
configs from the kernel images in the release's MSIs (CONFIG_IKCONFIG), so
they are the shipped ones, and prefetches the source hash. Kernels no release
covers any more are removed with their configs. Finally it rewrites the table
in README.md.

    ./update-kernels.py        # needs nix, msiextract (msitools) and curl

It prints one line per change, nothing when all is current. To take a
kernel's configs again, remove its entry from kernels.json and run it.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path
from typing import Any, Final

ROOT: Final = Path(__file__).resolve().parent
KERNELS_JSON: Final = ROOT / "kernels.json"
README: Final = ROOT / "README.md"

# 6.18.33.2 (WSL 2.7) lacks the DRM vblank timer helpers dxgdrm needs
# (dxgdrm ADR 0006).
MIN_KERNEL: Final = (6, 18, 40, 1)

TABLE_START: Final = "<!-- kernels:start -->"
TABLE_END: Final = "<!-- kernels:end -->"

Version = tuple[int, ...]


def version(s: str) -> Version:
    """
    >>> version("6.18.64.2-microsoft-standard-WSL2")
    (6, 18, 64, 2)
    >>> version("3.1.0")
    (3, 1, 0)
    """
    return tuple(int(p) for p in s.split("-")[0].split("."))


def fetch(url: str) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "wsl-kernel"})
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=60) as resp:
        data: bytes = resp.read()
        return data


def wsl_releases() -> list[dict[str, Any]]:
    """All published WSL releases, newest version first."""
    releases: list[dict[str, Any]] = []
    page = 1
    while True:
        batch = json.loads(fetch(f"https://api.github.com/repos/microsoft/WSL/releases?per_page=100&page={page}"))
        if not batch:
            break
        releases += [r for r in batch if not r["draft"] and re.fullmatch(r"[\d.]+", r["tag_name"])]
        page += 1
    return sorted(releases, key=lambda r: version(r["tag_name"]), reverse=True)


def kernel_of(packages_config: str) -> str | None:
    """
    >>> kernel_of('<package id="Microsoft.WSL.Kernel" version="6.18.64.2-1" />')
    '6.18.64.2'
    """
    m = re.search(r'id="Microsoft\.WSL\.Kernel" version="([\d.]+)-\d+"', packages_config, re.IGNORECASE)
    return m.group(1) if m else None


def shipped_kernels() -> dict[str, dict[str, Any]]:
    """Kernel version -> the WSL release to name for it.

    That is the oldest full release shipping the kernel, else the newest
    release if it is a pre-release. Kernel versions only grow with WSL
    versions, so the walk stops at the first full release below MIN_KERNEL.
    """
    found: dict[str, dict[str, Any]] = {}
    for i, rel in enumerate(wsl_releases()):
        if rel["prerelease"] and i > 0:
            continue
        tag = rel["tag_name"]
        kernel = kernel_of(fetch(f"https://raw.githubusercontent.com/microsoft/WSL/{tag}/packages.config").decode())
        if kernel is None:
            raise SystemExit(f"update-kernels.py: no Microsoft.WSL.Kernel in WSL {tag}'s packages.config")
        if version(kernel) < MIN_KERNEL:
            if not rel["prerelease"]:
                break
            continue
        # Walking down, an older full release replaces a newer one.
        if kernel not in found or not rel["prerelease"]:
            found[kernel] = rel
    return found


def extract_config(msi_url: str, extract_ikconfig: Path) -> bytes:
    with tempfile.TemporaryDirectory() as tmp:
        msi = Path(tmp) / "wsl.msi"
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", msi, msi_url], check=True)
        subprocess.run(["msiextract", "-C", tmp, msi], check=True, stdout=subprocess.DEVNULL)
        image = Path(tmp) / "PFiles64/WSL/tools/kernel"
        config = subprocess.run(["sh", extract_ikconfig, image], check=True, capture_output=True).stdout
    if not config.startswith(b"#\n# Automatically generated file"):
        raise SystemExit(f"update-kernels.py: no config in the kernel of {msi_url}")
    return config


def add_kernel(kernel: str, rel: dict[str, Any]) -> tuple[str, str]:
    """Writes both configs and returns the release (with LOCALVERSION) and hash."""
    prefetch = json.loads(
        subprocess.run(
            ["nix", "flake", "prefetch", "--json", f"github:microsoft/WSL2-Linux-Kernel/linux-msft-wsl-{kernel}"],
            check=True,
            capture_output=True,
        ).stdout
    )
    extract_ikconfig = Path(prefetch["storePath"]) / "scripts/extract-ikconfig"
    msis = {m.group(1): a["browser_download_url"] for a in rel["assets"] if (m := re.fullmatch(r"wsl\.[\d.]+\.(x64|arm64)\.msi", a["name"]))}
    x64 = extract_config(msis["x64"], extract_ikconfig)
    arm64 = extract_config(msis["arm64"], extract_ikconfig)
    localversion = re.search(rb'^CONFIG_LOCALVERSION="(.*)"$', x64, re.MULTILINE)
    release = kernel + (localversion.group(1).decode() if localversion else "")
    (ROOT / f"conf/kernel-{release}.conf").write_bytes(x64)
    (ROOT / f"conf/arm64/kernel-{release}.conf").write_bytes(arm64)
    return release, str(prefetch["hash"])


def readme_table(kernels: dict[str, dict[str, Any]]) -> str:
    """
    >>> print(readme_table({"6.18.64.2-x": {"wsl": "3.1.0", "prerelease": True}}))
    | Kernel | Shipped with |
    |---|---|
    | `6.18.64.2` | WSL 3.1.0 (pre-release) |
    """
    rows = ["| Kernel | Shipped with |", "|---|---|"]
    for release, k in kernels.items():
        pre = " (pre-release)" if k["prerelease"] else ""
        rows.append(f"| `{release.split('-')[0]}` | WSL {k['wsl']}{pre} |")
    return "\n".join(rows)


def main() -> None:
    kernels: dict[str, dict[str, Any]] = json.loads(KERNELS_JSON.read_text())
    shipped = shipped_kernels()
    by_version = {release.split("-")[0]: release for release in kernels}

    for kernel, rel in shipped.items():
        info = {"wsl": rel["tag_name"], "prerelease": rel["prerelease"]}
        if kernel in by_version:
            entry = kernels[by_version[kernel]]
            if {"wsl": entry["wsl"], "prerelease": entry["prerelease"]} != info:
                print(f"{kernel}: now shipped with WSL {info['wsl']}{' (pre-release)' if info['prerelease'] else ''}")
                entry.update(info)
            continue
        release, hash_ = add_kernel(kernel, rel)
        kernels[release] = {"hash": hash_, **info}
        print(f"added {kernel} (WSL {info['wsl']}{', pre-release' if info['prerelease'] else ''})")

    for kernel, release in by_version.items():
        if kernel not in shipped:
            del kernels[release]
            for conf in (ROOT / f"conf/kernel-{release}.conf", ROOT / f"conf/arm64/kernel-{release}.conf"):
                conf.unlink(missing_ok=True)
            print(f"removed {kernel} (no WSL release ships it)")

    kernels = dict(sorted(kernels.items(), key=lambda kv: version(kv[0])))
    KERNELS_JSON.write_text(json.dumps(kernels, indent=2) + "\n")

    readme = README.read_text()
    start, end = readme.index(TABLE_START) + len(TABLE_START), readme.index(TABLE_END)
    README.write_text(readme[:start] + "\n" + readme_table(kernels) + "\n" + readme[end:])


if __name__ == "__main__":
    if sys.argv[1:] == ["--test"]:
        import doctest

        sys.exit(doctest.testmod().failed)
    main()
