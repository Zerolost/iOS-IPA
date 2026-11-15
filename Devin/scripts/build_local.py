from __future__ import annotations

import argparse
import concurrent.futures
import glob
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import time
import uuid
import zipfile
import zlib

import yaml


def run(command: list[str]) -> None:
  result: subprocess.CompletedProcess[str] = subprocess.run(command, capture_output=True, text=True)
  if result.stdout:
    print(result.stdout, end="", flush=True)
  if result.stderr:
    print(result.stderr, end="", file=sys.stderr, flush=True)
  if result.returncode:
    raise RuntimeError(f"command failed: {command[0]} ({result.returncode})")


def icon(path: Path, size: int) -> None:
  def chunk(kind: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
  raw: bytes = b"".join(b"\x00" + bytes((0, 106, 255)) * size for _ in range(size))
  data: bytes = b"\x89PNG\r\n\x1a\n"
  data += chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
  data += chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
  path.write_bytes(data)


def inspect_macho(binary: Path) -> dict[str, object]:
  data: bytes = binary.read_bytes()
  magic, cpu, subtype, filetype, count, size, flags, reserved = struct.unpack_from("<8I", data)
  if magic != 0xFEEDFACF or cpu != 0x100000C or filetype != 2:
    raise RuntimeError("not an arm64 Mach-O executable")
  offset: int = 32
  report: dict[str, object] = {"architecture": "arm64", "signed": False}
  for index in range(count):
    kind, length = struct.unpack_from("<II", data, offset)
    if length < 8 or offset + length > len(data):
      raise RuntimeError("invalid Mach-O load command")
    if kind == 0x1D:
      report["signed"] = True
    if kind == 0x1B:
      report["uuid"] = str(uuid.UUID(bytes=data[offset + 8:offset + 24])).upper()
    if kind == 0x32:
      platform, minimum, sdk = struct.unpack_from("<III", data, offset + 8)
      report.update(platform=platform, minimum=f"{minimum >> 16}.{(minimum >> 8) & 255}", sdk=f"{sdk >> 16}.{(sdk >> 8) & 255}")
    offset += length
  if report["signed"] or report.get("platform") != 2:
    raise RuntimeError("binary must be unsigned iOS arm64")
  return report


def main() -> None:
  parser: argparse.ArgumentParser = argparse.ArgumentParser()
  parser.add_argument("--jobs", type=int, default=2)
  args: argparse.Namespace = parser.parse_args()
  root: Path = Path(__file__).resolve().parents[1]
  config: dict = yaml.safe_load((root / "project.yaml").read_text())
  sdk: Path = Path(os.path.expanduser(config.get("sdk", "~/.ios-sdk/iPhoneOS27.1.sdk")))
  sdk_info: dict = plistlib.loads((sdk / "SDKSettings.plist").read_bytes())
  sdk_version: str = str(sdk_info["Version"])
  minimum: str = str(config["min_ios"])
  name: str = config["name"]
  build: Path = root / "build-local"
  objects: Path = build / "objects"
  app: Path = build / "Payload" / f"{name}.app"
  if app.exists():
    shutil.rmtree(app)
  objects.mkdir(parents=True, exist_ok=True)
  app.mkdir(parents=True)
  flags: list[str] = ["-target", f"arm64-apple-ios{minimum}", "-isysroot", str(sdk), "-F", str(sdk / "System/Library/SubFrameworks"), "-fobjc-arc", "-fblocks", "-O2", "-g", "-fvisibility=hidden", "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", "-I", str(root / "Sources")]
  sources: list[Path] = sorted((root / "Sources").glob("*.m"))
  if not sources:
    raise RuntimeError("Objective-C sources missing")
  headers: bytes = b"".join(p.read_bytes() for p in sorted((root / "Sources").glob("*.h")))
  def compile_one(source: Path) -> Path:
    output: Path = objects / f"{source.name}.o"
    stamp: Path = output.with_suffix(".fingerprint")
    digest: str = hashlib.sha256(source.read_bytes() + headers + repr(flags).encode()).hexdigest()
    if not output.exists() or not stamp.exists() or stamp.read_text() != digest:
      run(["clang", *flags, "-c", str(source), "-o", str(output)])
      stamp.write_text(digest)
      print(f"compiled {source.name}", flush=True)
    return output
  with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(4, args.jobs))) as executor:
    outputs: list[Path] = list(executor.map(compile_one, sources))
  binary: Path = app / name
  link: list[str] = ["ld64.lld", "-arch", "arm64", "-platform_version", "ios", minimum, sdk_version, "-syslibroot", str(sdk), "-F", str(sdk / "System/Library/SubFrameworks"), "-o", str(binary), "-e", "_main", "-ObjC", "-dead_strip", "-no_adhoc_codesign", "-fatal_warnings", "-L", str(sdk / "usr/lib"), "-lSystem", "-lobjc", "-lc++", *map(str, outputs)]
  for framework in config["frameworks"]:
    link += ["-framework", framework]
  run(link)
  binary.chmod(0o755)
  info: dict = {"CFBundleExecutable": name, "CFBundleIdentifier": config["bundle_id"], "CFBundleName": name, "CFBundleDisplayName": config.get("display_name", name), "CFBundleShortVersionString": str(config["version"]), "CFBundleVersion": str(config["build"]), "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0", "MinimumOSVersion": minimum, "UIDeviceFamily": [1, 2], "LSRequiresIPhoneOS": True}
  info.update(config.get("info", {}))
  (app / "Info.plist").write_bytes(plistlib.dumps(info))
  for pattern in config.get("resources", []):
    for resource in glob.glob(str(root / pattern)):
      source: Path = Path(resource)
      if source.is_file():
        shutil.copy2(source, app / source.name)
  icon_dir: Path = root / "Resources" / "Icons"
  icon_dir.mkdir(parents=True, exist_ok=True)
  for filename, size in [("AppIcon60x60@2x.png", 120), ("AppIcon60x60@3x.png", 180), ("AppIcon76x76@2x~ipad.png", 152)]:
    icon(icon_dir / filename, size)
    shutil.copy2(icon_dir / filename, app / filename)
  required: list[str] = ["auth-capture.js", "auth-trace.js", "diagnostics.js", "AppIcon60x60@3x.png", "Info.plist", name]
  for filename in required:
    if not (app / filename).is_file() or not (app / filename).stat().st_size:
      raise RuntimeError(f"required resource missing: {filename}")
  report: dict = inspect_macho(binary)
  target: Path = build / f"{name}-{config['version']}-unsigned.ipa"
  with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as archive:
    for entry in sorted(app.rglob("*")):
      if entry.is_file():
        archive.write(entry, entry.relative_to(build))
  with zipfile.ZipFile(target) as archive:
    if archive.testzip():
      raise RuntimeError("IPA integrity failed")
  digest: str = hashlib.sha256(target.read_bytes()).hexdigest()
  (build / "SHA256SUMS.txt").write_text(f"{digest}  {target.name}\n")
  report.update(version=config["version"], build=config["build"], size=target.stat().st_size, sha256=digest, file=str(target), built_at=time.strftime("%Y-%m-%dT%H:%M:%S%z"))
  (build / "build-report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
  print(json.dumps(report, ensure_ascii=False), flush=True)


if __name__ == "__main__":
  main()
