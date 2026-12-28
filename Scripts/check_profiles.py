#!/usr/bin/env python3
"""Static conformance checks for Fluidity's exact-build target profiles.

The kernel half of Fluidity is fail-closed by construction: a profile whose
__TEXT base or slide does not line up with the downloaded kernelcache aborts
before any carrier runs. The cheap mistakes are elsewhere - a profile that no
RemoteCall table recognises, a template whose SHA no longer matches the
bundled resource, a plane pair from the wrong ANE generation, a 39-bit address
in a 64-bit-KVA entry, or a "pending calibration" entry that quietly grew a
carrier bit and would arm itself over another kernel's geometry.

This script catches those without a device, an SDK or any network access, so
it can run on any machine.

Usage:
    Scripts/check_profiles.py [--repo ROOT] [-v]

Exit status is non-zero when any check fails.
"""

from __future__ import annotations

import argparse
import hashlib
import re
import struct
import sys
from pathlib import Path

PROFILE_SOURCE = "sources/krw/target_profile.m"
REMOTECALL_HEADER = "Fluidity/remotecall/offsets_24a94425.h"
RESOURCE_DIR = "resources"

PENDING_SECTION = "## Registered, pending calibration"

# Devices whose kernel uses 39-bit KVA (0xfffffff0_xxxxxxxx) versus the
# 64-bit-KVA generation (0xfffffe00_xxxxxxxx). Keep this table in step with the
# kernelcache, not with the device's marketing name: iPad13,8 (M1) on 24A446 is
# 64-bit KVA while iPad16,1 (M4) on 24B156 is 39-bit.
KVA_39BIT_PREFIXES = ("iPhone12,", "iPhone15,", "iPhone16,", "iPad16,")
KVA_64BIT_PREFIXES = ("iPhone18,", "iPhone19,", "iPad13,")

# Mirrors KRWTargetProfileIsArmed() in sources/krw/target_profile.m.
KERNEL_IO_CAPABILITY_NAMES = (
    "KRWCapabilityBootKCRead",
    "KRWCapabilityBootKCWrite",
    "KRWCapabilityTransientZeroWrite",
    "KRWCapabilityArbitraryMappedRead",
    "KRWCapabilityArbitraryMappedWrite",
)

# Fields a registered-but-unarmed entry must leave at zero: another kernel's
# geometry reused as a placeholder is exactly what this entry type exists to
# prevent.
PENDING_FORBIDDEN_FIELDS = (
    "traceRingBase",
    "traceRingCounter",
    "scratchBase",
    "scratchSize",
    "textExecBase",
    "textExecProbeSize",
    "hostVMInfo64ControlBase",
    "hostVMInfo64DataBase",
    "hostVMInfo64Size",
    "bulkReadControlBase",
    "bulkReadDataBase",
    "bulkReadFlavor",
    "bulkReadCount",
    "bulkReadAckControlBase",
    "bulkReadAckDataBase",
    "bulkReadAckFlavor",
    "bulkReadAckCount",
    "readPostObjectLinkOffset",
    "readSinkLowPlane",
    "readSinkHighPlane",
    "hwxCPUSubtype",
    "writeLowPlane",
    "writeHighPlane",
    "exactBindVectorOffset",
    "zeroMapCount",
)

PENDING_FORBIDDEN_STRINGS = (
    "readTemplate",
    "readTemplateSHA256",
    "writeTemplate",
    "writeTemplateSHA256",
    "exactWriteTemplate",
    "exactWriteTemplateSHA256",
    "zeroTemplate",
    "zeroTemplateSHA256",
)

READ_SINK_PAIRS = {(235, 236), (237, 238)}
WRITE_PLANE_PAIRS = {(91, 92), (93, 94)}
HWX_MAGIC = 0xBEEFFACE
HWX_VERSION = 0x80


class Failure(Exception):
    pass


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def split_blocks(array_text: str) -> list[str]:
    blocks, depth, start = [], 0, None
    for index, char in enumerate(array_text):
        if char == "{":
            if depth == 0:
                start = index + 1
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0 and start is not None:
                blocks.append(array_text[start:index])
                start = None
    return blocks


def fields_of(block: str) -> dict[str, str]:
    """Collect `.name = value` pairs, tolerating multi-line values."""
    result: dict[str, str] = {}
    for match in re.finditer(r"\.(\w+)\s*=", block):
        name = match.group(1)
        index = match.end()
        depth = 0
        in_string = False
        value_chars: list[str] = []
        while index < len(block):
            char = block[index]
            if in_string:
                if char == "\\":
                    value_chars.append(block[index:index + 2])
                    index += 2
                    continue
                if char == '"':
                    in_string = False
            elif char == '"':
                in_string = True
            elif char in "([":
                depth += 1
            elif char in ")]":
                depth -= 1
            elif char == "," and depth == 0:
                break
            value_chars.append(char)
            index += 1
        result[name] = " ".join("".join(value_chars).split())
    return result


def parse_int(value: str) -> int:
    cleaned = value.replace("ULL", "").replace("UL", "").replace("U", "").strip()
    cleaned = re.sub(r"^\((?:uint\d+_t|size_t|NSUInteger)\)", "", cleaned)
    return int(cleaned, 0)


def parse_profiles(root: Path) -> list[dict[str, object]]:
    source = strip_comments((root / PROFILE_SOURCE).read_text())
    start = source.find("kProfiles[] = {")
    if start < 0:
        raise Failure(f"{PROFILE_SOURCE}: kProfiles[] not found")
    array_start = source.index("{", start)
    array_end = source.rindex("};")
    profiles = []
    for block in split_blocks(source[array_start + 1:array_end]):
        raw = fields_of(block)
        if "machine" not in raw:
            continue
        entry: dict[str, object] = {}
        for key, value in raw.items():
            if value.startswith('"'):
                entry[key] = value.strip('"')
            else:
                try:
                    entry[key] = parse_int(value)
                except ValueError:
                    entry[key] = value
        profiles.append(entry)
    if not profiles:
        raise Failure("no profiles parsed")
    return profiles


def parse_remotecall_tuples(root: Path) -> set[tuple[str, str]]:
    header = strip_comments((root / REMOTECALL_HEADER).read_text())
    pairs = re.findall(
        r'KRWDuoSystemValueEquals\(\s*"hw\.machine"\s*,\s*"([^"]+)"\s*\)\s*&&\s*'
        r'KRWDuoSystemValueEquals\(\s*"kern\.osversion"\s*,\s*"([^"]+)"\s*\)',
        header,
    )
    if not pairs:
        raise Failure(f"{REMOTECALL_HEADER}: no device/build tuples found")
    return {(machine, build) for machine, build in pairs}


def _table_rows(text: str) -> list[tuple[str, str, tuple[str, ...]]]:
    """Rows of a README table: (label, build, machines)."""
    rows = []
    for line in text.splitlines():
        match = re.match(r"\|\s*([^|]+?)\s*\|\s*[^|]+?\s*\|\s*`([^`]+)`\s*\|", line)
        if not match:
            continue
        label, build = match.group(1), match.group(2)
        machines = tuple(re.findall(r"`([^`]+)`", label))
        if machines:
            rows.append((label.strip(), build, machines))
    return rows


def parse_readme_tables(root: Path) -> tuple[list[tuple[str, str, tuple[str, ...]]],
                                             list[tuple[str, str, tuple[str, ...]]]]:
    """(supported, pending) rows, split on the pending section heading."""
    readme = (root / "README.md").read_text()
    if PENDING_SECTION in readme:
        supported_text, pending_text = readme.split(PENDING_SECTION, 1)
    else:
        supported_text, pending_text = readme, ""
    return _table_rows(supported_text), _table_rows(pending_text)


def check_hwx_template(root: Path, name: str, declared_size: int,
                       declared_sha: str, label: str) -> None:
    path = root / RESOURCE_DIR / f"{name}.hwx"
    if not path.exists():
        raise Failure(f"{label}: template {path} is missing")
    data = path.read_bytes()
    if len(data) != declared_size:
        raise Failure(
            f"{label}: {name}.hwx is {len(data)} bytes, profile says {declared_size}")
    digest = hashlib.sha256(data).hexdigest()
    if digest != declared_sha:
        raise Failure(f"{label}: {name}.hwx sha256 {digest} != profile {declared_sha}")
    magic, version, _subtype = struct.unpack_from("<III", data, 0)
    if magic != HWX_MAGIC or version != HWX_VERSION:
        raise Failure(f"{label}: {name}.hwx header is not a sealed HWX artifact")


def hwx_source_subtype(root: Path, name: str) -> int:
    data = (root / RESOURCE_DIR / f"{name}.hwx").read_bytes()
    return struct.unpack_from("<I", data, 8)[0]


def is_armed(capabilities: str) -> bool:
    return any(name in capabilities for name in KERNEL_IO_CAPABILITY_NAMES)


def check_kva_width(label: str, machine: str, base: int) -> None:
    if machine.startswith(KVA_39BIT_PREFIXES):
        if base >> 32 != 0xFFFFFFF0:
            raise Failure(f"{label}: 39-bit KVA device with base {base:#x}")
    elif machine.startswith(KVA_64BIT_PREFIXES):
        if base >> 32 != 0xFFFFFE00:
            raise Failure(f"{label}: 64-bit KVA device with base {base:#x}")
    else:
        raise Failure(
            f"{label}: {machine} is missing from the KVA width tables in this script")


def check_pending_entry(profile: dict[str, object], label: str, machine: str) -> None:
    base = int(profile["staticKernelBase"])
    if not base:
        raise Failure(f"{label}: staticKernelBase is zero")
    check_kva_width(label, machine, base)
    if not int(profile.get("imageSize", 0)):
        raise Failure(f"{label}: imageSize is zero")

    for field in PENDING_FORBIDDEN_FIELDS:
        if int(profile.get(field, 0)):
            raise Failure(
                f"{label}: pending entry sets {field} to "
                f"{int(profile[field]):#x}; unarmed entries carry no carrier geometry")
    for field in PENDING_FORBIDDEN_STRINGS:
        if str(profile.get(field, "")):
            raise Failure(
                f"{label}: pending entry sets {field}; unarmed entries carry no templates")


def check_armed_entry(root: Path, profile: dict[str, object], label: str,
                      machine: str) -> None:
    base = int(profile["staticKernelBase"])
    if not base:
        raise Failure(f"{label}: staticKernelBase is zero")
    check_kva_width(label, machine, base)

    image_size = int(profile.get("imageSize", 0))
    scratch_base = int(profile.get("scratchBase", 0))
    scratch_size = int(profile.get("scratchSize", 0))
    if image_size and scratch_base:
        if scratch_size != 0x3000:
            raise Failure(f"{label}: scratchSize {scratch_size:#x} != 0x3000")
        if not base < scratch_base < base + image_size:
            raise Failure(f"{label}: scratchBase {scratch_base:#x} is outside the image")

    host_size = int(profile.get("hostVMInfo64Size", 0))
    if host_size and host_size != 0x1A0:
        raise Failure(f"{label}: hostVMInfo64Size {host_size:#x} != 0x1a0")

    read_pair = (int(profile.get("readSinkLowPlane", 0)),
                 int(profile.get("readSinkHighPlane", 0)))
    write_pair = (int(profile.get("writeLowPlane", 0)),
                  int(profile.get("writeHighPlane", 0)))
    if read_pair != (0, 0) and read_pair not in READ_SINK_PAIRS:
        raise Failure(f"{label}: sink planes {read_pair} are not a known pair")
    if write_pair != (0, 0) and write_pair not in WRITE_PLANE_PAIRS:
        raise Failure(f"{label}: UMAX planes {write_pair} are not a known pair")

    subtype = int(profile.get("hwxCPUSubtype", 0))
    for key in ("readTemplate", "writeTemplate", "exactWriteTemplate", "zeroTemplate"):
        name = str(profile.get(key, ""))
        if not name:
            raise Failure(f"{label}: {key} is empty")
        size_key = key.replace("Template", "TemplateSize")
        sha_key = key.replace("Template", "TemplateSHA256")
        check_hwx_template(root, name, int(profile[size_key]),
                           str(profile[sha_key]), label)
        source_subtype = hwx_source_subtype(root, name)
        if not subtype:
            raise Failure(f"{label}: hwxCPUSubtype is zero")
        if source_subtype not in (7, subtype):
            raise Failure(
                f"{label}: {name}.hwx subtype {source_subtype} cannot be "
                f"retargeted to profile subtype {subtype}")

    zero_count = int(profile.get("zeroMapCount", 0))
    expected_zero = 2 if str(profile.get("zeroTemplate")) == "zero_h18_template" else 1
    if zero_count != expected_zero:
        raise Failure(
            f"{label}: zeroMapCount {zero_count} != {expected_zero} for "
            f"{profile.get('zeroTemplate')}")

    bulk_base = int(profile.get("bulkReadControlBase", 0))
    if bulk_base:
        if int(profile.get("bulkReadFlavor", 0)) != 3 or \
                int(profile.get("bulkReadCount", 0)) != 4:
            raise Failure(f"{label}: bulk read slot is not flavor 3 / count 4")
        if int(profile.get("bulkReadAckFlavor", 0)) != 5 or \
                int(profile.get("bulkReadAckCount", 0)) != 12:
            raise Failure(f"{label}: bulk ack slot is not flavor 5 / count 12")


def check_profiles(root: Path, verbose: bool) -> list[str]:
    problems: list[str] = []
    warnings: list[str] = []
    profiles = parse_profiles(root)
    remotecall = parse_remotecall_tuples(root)
    supported_rows, pending_rows = parse_readme_tables(root)
    seen: dict[tuple[str, str], str] = {}
    pending_tuples: set[tuple[str, str]] = set()

    for label, build, machines in pending_rows:
        for machine in machines:
            pending_tuples.add((machine, build))

    for profile in profiles:
        machine = str(profile["machine"])
        build = str(profile["build"])
        identifier = str(profile["identifier"])
        label = f"{machine}/{build}"
        capabilities = str(profile.get("capabilities", ""))
        armed = is_armed(capabilities)

        try:
            if identifier != f"{machine.lower()}-{build}":
                raise Failure(
                    f"{label}: identifier {identifier!r} is not '<machine>-<build>'")
            if (machine, build) in seen:
                raise Failure(f"{label}: duplicate tuple (also {seen[(machine, build)]})")
            seen[(machine, build)] = identifier

            if armed:
                check_armed_entry(root, profile, label, machine)
                if (machine, build) not in remotecall:
                    warnings.append(
                        f"{label}: kernel read/write profile only - no RemoteCall "
                        f"tuple in {REMOTECALL_HEADER}, so the animation path "
                        f"stays disabled")
            elif (machine, build) in pending_tuples:
                check_pending_entry(profile, label, machine)
                if (machine, build) in remotecall:
                    raise Failure(
                        f"{label}: unarmed entry has a RemoteCall tuple; remove "
                        f"the tuple or arm the profile")
            else:
                warnings.append(
                    f"{label}: unarmed profile that no README table advertises")

            if verbose:
                state = "armed" if armed else "pending"
                print(f"  ok  {identifier:<24} {state:<7} base="
                      f"{int(profile['staticKernelBase']):#018x} "
                      f"image={int(profile.get('imageSize', 0)):#x}")
        except Failure as failure:
            problems.append(str(failure))

    # A README row is a promise to users. "Supported" promises a working
    # profile plus a RemoteCall tuple; "pending calibration" promises a named
    # profile that is explicitly unarmed.
    for label, build, machines in supported_rows:
        for machine in machines:
            if (machine, build) not in seen:
                problems.append(
                    f"README lists {machine} on build {build} as supported but "
                    f"there is no profile entry")
            if (machine, build) not in remotecall:
                problems.append(
                    f"README lists {machine} on build {build} as supported but the "
                    f"RemoteCall table does not recognise the tuple")

    armed_profiles = {
        (str(item["machine"]), str(item["build"]))
        for item in profiles
        if is_armed(str(item.get("capabilities", "")))
    }
    for label, build, machines in pending_rows:
        for machine in machines:
            if (machine, build) not in seen:
                problems.append(
                    f"README pending row lists {machine} on build {build} but "
                    f"there is no profile entry")
            if any((machine, build) == (m, b) for _, b, ms in supported_rows for m in ms):
                problems.append(
                    f"README lists {machine} on build {build} as both supported "
                    f"and pending")
            if (machine, build) in armed_profiles:
                problems.append(
                    f"README lists {machine} on build {build} as pending but its "
                    f"profile carries kernel-I/O capabilities")

    if verbose:
        for warning in warnings:
            print(f"  warn {warning}")
        print(f"  ..  {len(profiles)} profiles, {len(remotecall)} RemoteCall tuples, "
              f"{sum(len(m) for _, _, m in supported_rows)} supported + "
              f"{sum(len(m) for _, _, m in pending_rows)} pending rows")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=Path(__file__).resolve().parent.parent,
                        type=Path, help="repository root (default: parent of Scripts/)")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()

    print(f"checking {args.repo}")
    try:
        problems = check_profiles(args.repo, args.verbose)
    except Failure as failure:
        print(f"FAIL {failure}")
        return 1
    if problems:
        for problem in problems:
            print(f"FAIL {problem}")
        return 1
    print("PASS profiles are internally consistent; supported rows have a profile and a "
          "RemoteCall tuple, pending rows are registered and unarmed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
