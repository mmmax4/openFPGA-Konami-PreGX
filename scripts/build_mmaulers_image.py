#!/usr/bin/env python3
"""Repack the original Monster Maulers EAA ROMs into a private Pocket image."""

import argparse
import json
import zipfile
import zlib
from pathlib import Path

import audit_roms
import build_mtlchamp_image as martial


ROOT = Path(__file__).resolve().parents[1]
SET = "mmaulers"
TITLE = "Monster Maulers (ver EAA)"
REGION_SIZES = {
    "maincpu": 0x400000,
    "soundcpu": 0x40000,
    "k056832": 0x600000,
    "k055673": 0xA00000,
    "gfx3": 0x180000,
    "gfx4": 0x80000,
    "k054539": 0x400000,
    "eeprom": 0x80,
}
# The image stores big-endian words. ROZ map words pair attribute and code
# bytes. ROZ characters contain eight consecutive columns per 64-word block.
SEGMENTS = (
    ("maincpu", 0x0000000, 0x200000),
    ("soundcpu", 0x0200000, 0x040000),
    ("tile_rows5", 0x0240000, 0x280000),
    ("k054539", 0x04C0000, 0x400000),
    ("sprite_rows10", 0x08C0000, 0xA00000),
    ("roz_map_words", 0x12C0000, 0x080000),
    ("roz_chars_columns", 0x1340000, 0x180000),
    ("eeprom", 0x14C0000, 0x000080),
)


def canonical_regions(rom_zip, driver):
    source = driver.read_bytes()
    if martial.sha(source) != martial.DRIVER_SHA256:
        raise ValueError("Frozen MAME driver changed")
    title, rotation, regions, parts = audit_roms.declarations(source.decode(), SET)
    if (title, rotation) != (TITLE, "ROT0") or len(parts) != 22:
        raise ValueError("Unexpected game declarations")
    if {r["name"]: r["bytes"] for r in regions} != REGION_SIZES:
        raise ValueError("Unexpected MAME region layout")
    checks, extras = audit_roms.audit_zip(rom_zip, parts)
    if extras or any(entry["status"] != "pass" for entry in checks):
        names = [entry["expected"]["filename"] for entry in checks if entry["status"] != "pass"]
        names.extend(entry["filename"] for entry in extras)
        raise ValueError(f"Original ROM audit failed for {', '.join(names)}")

    canonical = {name: bytearray(size) for name, size in REGION_SIZES.items()}
    coverage = {name: bytearray(size) for name, size in REGION_SIZES.items()}
    with zipfile.ZipFile(rom_zip) as archive:
        for part in parts:
            name, region = part["filename"], part["region"]
            payload = archive.read(name)
            martial.place(canonical[region], coverage[region], payload,
                          part["offset"], part["load_method"])
    return canonical, checks


def sprite_rows(canonical):
    rows = bytearray(len(canonical))
    for lane in range(8):
        rows[lane::10] = canonical[lane:0x800000:8]
    for lane in range(2):
        rows[8 + lane::10] = canonical[0x800000 + lane::2]
    return rows


def sprite_planes(rows):
    canonical = bytearray(len(rows))
    for lane in range(8):
        canonical[lane:0x800000:8] = rows[lane::10]
    for lane in range(2):
        canonical[0x800000 + lane::2] = rows[8 + lane::10]
    return canonical


def transpose_roz_chars(chars):
    transposed = bytearray(len(chars))
    for tile in range(0, len(chars), 256):
        for column in range(16):
            start = tile + column * 16
            transposed[start:start + 16] = chars[tile + column:tile + 256:16]
    return transposed


def pack_image(canonical):
    roz_map = bytearray(REGION_SIZES["gfx4"])
    roz_map[0::2] = canonical["gfx4"][:0x40000]
    roz_map[1::2] = canonical["gfx4"][0x40000:]
    data = (
        canonical["maincpu"][:0x200000],
        canonical["soundcpu"],
        canonical["k056832"][:0x280000],
        canonical["k054539"],
        sprite_rows(canonical["k055673"]),
        roz_map,
        transpose_roz_chars(canonical["gfx3"]),
        canonical["eeprom"],
    )
    image = bytearray()
    records = []
    for (name, offset, size), payload in zip(SEGMENTS, data):
        if len(image) != offset or len(payload) != size:
            raise ValueError(f"Unexpected image layout at {name}")
        image.extend(payload)
        records.append({"name": name, "offset": offset, "bytes": size, "sha256": martial.sha(payload)})
    return image, records


def verify_image(image, canonical):
    segments = {name: image[offset:offset + size] for name, offset, size in SEGMENTS}
    recovered = {
        "maincpu": segments["maincpu"] + bytes(0x200000),
        "soundcpu": segments["soundcpu"],
        "k056832": segments["tile_rows5"] + bytes(0x380000),
        "k054539": segments["k054539"],
        "k055673": sprite_planes(segments["sprite_rows10"]),
        "gfx4": segments["roz_map_words"][0::2] + segments["roz_map_words"][1::2],
        "gfx3": transpose_roz_chars(segments["roz_chars_columns"]),
        "eeprom": segments["eeprom"],
    }
    for name in REGION_SIZES:
        if recovered[name] != canonical[name]:
            raise ValueError(f"Pocket image does not reconstruct MAME region {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rom-zip", type=Path, default=ROOT / "roms/mmaulers.zip")
    parser.add_argument("--driver", type=Path,
                        default=ROOT / "ref/mame0289/mystwarr.cpp")
    parser.add_argument("--destination", type=Path, default=ROOT / "private/mmaulers-m6")
    args = parser.parse_args()
    if args.destination.exists():
        parser.error("Destination exists. Choose a directory for the new image.")

    original_zip_sha = audit_roms.sha256_file(args.rom_zip)
    canonical, members = canonical_regions(args.rom_zip, args.driver)
    image, segments = pack_image(canonical)
    verify_image(image, canonical)
    if audit_roms.sha256_file(args.rom_zip) != original_zip_sha:
        raise ValueError("ROM ZIP changed during packing")

    args.destination.mkdir(parents=True)
    target = args.destination / f"{SET}.rom"
    with target.open("xb") as handle:
        handle.write(image)
    image_sha = martial.sha(image)
    if audit_roms.sha256_file(target) != image_sha:
        raise ValueError("Written ROM image does not match the verified bytes")

    record = {
        "schema": 1,
        "reviewer": "m6_rom",
        "status": "verified_original_image",
        "set": SET,
        "title": TITLE,
        "mame_tag": "mame0289",
        "mame_commit": martial.MAME_COMMIT,
        "driver_sha256": martial.DRIVER_SHA256,
        "source_zip_sha256": original_zip_sha,
        "builder_inputs_sha256": {
            Path(path).name: audit_roms.sha256_file(Path(path))
            for path in (__file__, audit_roms.__file__, martial.__file__)
        },
        "original_rom_audit": members,
        "canonical_regions_sha256": {name: martial.sha(data) for name, data in canonical.items()},
        "segments": segments,
        "image_path": str(target.resolve()),
        "image_bytes": len(image),
        "image_sha256": image_sha,
        "prefix_crc32": f"{zlib.crc32(image[:256]):08x}",
        "image_crc32": f"{zlib.crc32(image):08x}",
        "last_byte_address": len(image) - 1,
        "sdram_word_bases": {"tile": 0, "pcm": 0x140000, "sprite": 0x340000, "roz_chr": 0x900000},
        "psram0_word_bases": {"roz_map": 0x0C0000},
        "original_rom_roundtrip": True,
        "canonical_image_roundtrip": True,
        "rom_program_graphics_eeprom_patched": False,
        "hardware_verified": False,
    }
    with (args.destination / "image.json").open("x") as handle:
        json.dump(record, handle, indent=2)
        handle.write("\n")
    print(json.dumps({key: record[key] for key in ("image_path", "image_bytes", "image_sha256",
                                                  "prefix_crc32", "image_crc32", "last_byte_address")}))


if __name__ == "__main__":
    main()
