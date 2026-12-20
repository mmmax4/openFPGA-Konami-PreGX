# Original ROM setup

**gaiapols / Gaiapolis (ver EAF)**, **mystwarr / Mystic Warriors (ver EAA)**
**viostorm / Violent Storm (ver EAC)**, **metamrph / Metamorphic Force (ver EAA)** and
**mtlchamp / Martial Champion (ver EAB)** are playable selections. Supply your own complete original sets, including their
factory EEPROM members. No program, graphics, sample or EEPROM patch is applied.
The recipe/builders check original sizes/checksums and preserve original data.

Create the ignored working folders and fetch the pinned source references:

```sh
mkdir -p roms private evidence
python3 scripts/fetch_dependencies.py
```

For Gaiapolis:

```sh
python3 tools/mra_build.py gaiapolis.mra /path/to/gaiapols.zip private/gaiapols.rom
```

For Mystic Warriors, place your original `mystwarr.zip` in `roms/`, then run:

```sh
python3 scripts/build_mystic_regions.py
python3 scripts/verify_mystic_regions.py
python3 scripts/build_m2_memory_image.py --regions private/mystwarr-regions --source-manifest evidence/mystwarr-regions.json --rom-zip roms/mystwarr.zip --output private/mystwarr.rom --evidence private/mystwarr-image.json
python3 scripts/verify_m2_memory_image.py --source private/mystwarr-regions --source-manifest evidence/mystwarr-regions.json --image private/mystwarr.rom --builder-evidence private/mystwarr-image.json --rom-zip roms/mystwarr.zip --output private/mystwarr-image-review.json
```

The transport image is reversible; the independent verifier reconstructs and
compares all17 original members. Existing outputs are preserved: use fresh
working paths when repeating the process.

For Violent Storm, place the original `viostorm.zip` in `roms/`, then run:

```sh
python3 scripts/build_viostorm_image.py
python3 scripts/verify_viostorm_image.py --image private/viostorm-m3/viostorm.rom --rom-zip roms/viostorm.zip
```

This uses the frozen MAME 0.289 declarations. The verifier independently recovers
original members from the transport image, checks original CRC/SHA1 and compares
them to the original archive. No original bytes are replaced.

For Metamorphic Force, place the original EAA `metamrph.zip` in `roms/`, then run:

```sh
python3 scripts/build_metamrph_image.py
```

This uses pinned MAME0.289 declarations, checks all15 original members' sizes,
CRC/SHA1, reverses every placement immediately, and verifies reversible tile
packing. The default output is `private/metamrph-m4/metamrph.rom`. Original
factory EEPROM bytes initialize only the ROM image; an existing save is never
installed or replaced. Use fresh output paths for repeated builds.

For Martial Champion, place the original EAB `mtlchamp.zip` in `roms/` and run:

```sh
python3 scripts/build_mtlchamp_image.py
```

The builder uses pinned MAME 0.289 declarations. It checks each original member
and reverses its transport packing for verification. The game image is
`private/mtlchamp-m5/mtlchamp.rom`. Use fresh output paths for repeated builds.

For Monster Maulers, place the original EAA `mmaulers.zip` in `roms/` and run:

```sh
python3 scripts/build_mmaulers_image.py
```

The builder writes `private/mmaulers-m6/mmaulers.rom` and verifies the reversible
ROM layout, including the sprite planes and the ROZ character ordering.

The Violent Storm and Metamorphic Force builders accept extra ZIP entries and chip
files in subfolders. Each required chip must match the pinned filename, size,
CRC32 and SHA-1. Put all required files in one ZIP when using a split MAME set.
[Two sample MRA recipes](../tools/mra/) reproduce the same images with
`tools/mra_build.py`.

## Pocket installation

Install the four runtime trees and place the generated images under
**`Assets/pregx/mmmax4.pregx/`**, beside the game-selection JSON files.
This is the core-specific directory used by the ROM data slot.

| Game | ROM image | Save |
| --- | --- | --- |
| Gaiapolis | `gaiapols.rom` | `gaiapols.sav` |
| Mystic Warriors | `mystwarr.rom` | `mystwarr.sav` |
| Violent Storm | `viostorm.rom` | `viostorm.sav` |
| Metamorphic Force | `metamrph.rom` | `metamrph.sav` |
| Martial Champion | `mtlchamp.rom` | `mtlchamp.sav` |
| Monster Maulers | `mmaulers.rom` | `mmaulers.sav` |

Open **Arcade Multi → Konami pre-GX** and select an installed game. Keep
existing save files in `Saves/pregx/mmmax4.pregx/`.
