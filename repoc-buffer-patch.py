#!/usr/bin/env python3
"""Reapply the tested repoc buffer patch when the x86-64 ELF layout matches."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import stat
import struct

from elftools.elf.elffile import ELFFile

INVENTORY = re.compile(
    rb"\x48\xc7\x04\x24\x00\x00\x04\x00"  # stderr capacity: 256 KiB
    rb"\x4c\x8d\xbd....\x41\xb8(?P<stdout>\x00\x00\x04\x00|\x00\x00\x10\x00)"
    rb"\x4c\x89\xff\x31\xf6\x31\xd2\x31\xc9\x45\x31\xc9\xe8(?P<call>....)",
    re.DOTALL,
)
FORM = re.compile(
    rb"\x48\xc7\x43\x78(?P<capacity>\x00\x10\x00\x00|\x00\x00\x01\x00)"
    rb"\x41\xbd(?P<register>(?P=capacity))\xbf\x01\x00\x00\x00"
    rb"\xbe(?P<allocation>(?P=capacity))\xe8",
    re.DOTALL,
)


def symbol(elf, name):
    table = elf.get_section_by_name(".symtab")
    candidates = [
        item for item in (table.get_symbol_by_name(name) or []) if
        item["st_info"]["type"] == "STT_FUNC" and
        isinstance(item["st_shndx"], int) and item["st_size"] > 0
    ] if table is not None else []
    if len(candidates) != 1:
        raise ValueError(f"expected one defined function symbol for {name}")
    return candidates[0]


def locate(elf, data, name, pattern):
    entry = symbol(elf, name)
    section = elf.get_section(entry["st_shndx"])
    relative = entry["st_value"] - section["sh_addr"]
    if not section["sh_flags"] & 4 or not 0 <= relative <= section["sh_size"] - entry["st_size"]:
        raise ValueError(f"{name} is outside a valid executable section")
    offset = section["sh_offset"] + relative
    matches = list(pattern.finditer(data[offset:offset + entry["st_size"]]))
    if len(matches) != 1:
        raise ValueError(f"expected one supported instruction sequence in {name}; found {len(matches)}")
    return offset, entry["st_value"], matches[0]


def make_patch(source):
    with source.open("rb") as stream:
        data = stream.read()
        stream.seek(0)
        elf = ELFFile(stream)
        if (elf.elfclass, elf.little_endian, elf["e_machine"], elf["e_type"]) != (
            64, True, "EM_X86_64", "ET_EXEC"
        ):
            raise ValueError("expected a little-endian amd64 ELF executable")
        inv_offset, inv_address, inv = locate(elf, data, "si_get_packages", INVENTORY)
        form_offset, _, form = locate(elf, data, "si_post_data_add", FORM)
        displacement, = struct.unpack("<i", inv["call"])
        if inv_address + inv.end("call") + displacement != symbol(elf, "exec_iobuf_init")["st_value"]:
            raise ValueError("inventory signature did not call exec_iobuf_init")

    patched = bytearray(data)
    for offset, match, group, value in [
        (inv_offset, inv, "stdout", 0x100000),
        (form_offset, form, "capacity", 0x10000),
        (form_offset, form, "register", 0x10000),
        (form_offset, form, "allocation", 0x10000),
    ]:
        struct.pack_into("<I", patched, offset + match.start(group), value)
    return data, patched


BINARY_NAMES = ("pfSense-repoc", "pfSense-repoc-static")
SUFFIX = ".1MiB-form64K"


def prepare_build(directory, build_id):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._,+-]{0,79}", build_id):
        raise ValueError("invalid repoc package version")
    entries = []
    for name in BINARY_NAMES:
        source = directory / name
        original, patched = make_patch(source)
        if original == patched:
            raise ValueError(f"{source} is already patched; use the package original")
        output = directory / (name + SUFFIX)
        if output.exists() and output.read_bytes() != patched:
            raise ValueError(f"existing output does not match the patch: {output}")
        entries.append((source, output, original, patched))

    hashes = [hashlib.sha256(entry[i]).hexdigest() for i in (2, 3) for entry in entries]
    manifest = directory / "repoc-build.manifest"
    contents = ("\n".join(["repoc-buffer-patch-v1", build_id, *hashes]) + "\n").encode("ascii")
    if manifest.exists() and manifest.read_bytes() != contents:
        raise ValueError(f"existing manifest does not match: {manifest}")
    for source, output, _, patched in entries:
        if not output.exists():
            with output.open("xb") as handle:
                handle.write(patched)
            os.chmod(output, stat.S_IMODE(source.stat().st_mode))
        if output.read_bytes() != patched:
            raise OSError(f"output verification failed: {output}")
    if not manifest.exists():
        with manifest.open("xb") as handle:
            handle.write(contents)
    print(f"Verified both patched outputs and manifest: {manifest}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("-o", "--output", type=Path)
    parser.add_argument("--build-id", help="prepare both binaries in the given directory and write an installer manifest")
    args = parser.parse_args()
    if args.build_id:
        if args.output:
            parser.error("--output applies to single-binary mode only")
        try:
            prepare_build(args.binary, args.build_id)
        except (OSError, ValueError) as error:
            parser.exit(1, f"repoc patch: {error}\n")
        return
    destination = args.output or args.binary.with_name(args.binary.name + ".1MiB-form64K")
    try:
        data, patched = make_patch(args.binary)
        if patched == data:
            print("Input already has both buffer changes. No file written.")
            return
        with destination.open("xb") as output:
            output.write(patched)
        os.chmod(destination, stat.S_IMODE(args.binary.stat().st_mode))
        if destination.read_bytes() != patched:
            raise OSError("output verification failed")
    except (OSError, ValueError) as error:
        parser.exit(1, f"repoc patch: {error}\n")
    count = sum(a != b for a, b in zip(data, patched))
    print(f"Input SHA-256:  {hashlib.sha256(data).hexdigest()}")
    print(f"Output SHA-256: {hashlib.sha256(patched).hexdigest()}")
    print(f"Wrote {destination} ({count} bytes changed).")


if __name__ == "__main__":
    main()
