# Changelog

## 0.6.0 — 2026-12-20

- Add Monster Maulers (ver EAA) with its original ROM builder, independent save
  and game preset.
- Correct the Monster Maulers palette and ROZ fetch behavior and improve sprite
  throughput in the Red Dragon demo. Red Dragon and the Golem scene were tested on Pocket.
- Offer Fill screen for horizontal games and keep all seven Pocket Interact menus within the tested size.
- Accept valid Violent Storm and Metamorphic Force ROM ZIPs with additional entries
  or nested chip files. Document the core-specific ROM directory.
- Restore the original six-game banner and add lossless Pocket screenshots.

## 0.5.0

- Add the original EAB revision of Martial Champion with independent settings and saves.
- Correct its frame alignment, K056832 line-scroll and sprite/tile effects, including
  Continue, Jin's lanterns and Rachel's Shadow Attack. A missing band in the trail
  has been observed in the Egypt stage on Pocket.
- Restore the Martial Champion banner logo to its original position and encode the
  mmmax4 creator icon in the format consumed by Pocket and openFPGA Library.

## 0.4.0 — 2026-11-08

- Adds Metamorphic Force (ver EAA), confirmed working on Pocket, with original-data ROM builder, separate save/settings and matching menu preset.
- Adds the K053250 road/zoom plane, two-chip PCM profile and original board timing/controls, with shared RAM integration for Pocket.
- Preserves Violent Storm sprite-row fixes, Gaiapolis0.3.2 graphics/audio and Mystic Warriors0.2.1 intro-name workaround.
- Restores Metamorphic Force in its original banner slot, retaining existing logo positions and hiding pending games.
- Adds lossless Pocket title/gameplay captures, exact corresponding source and updater-compatible three-component release filenames.
- SD ZIP remains four runtime trees plus one README; no ROM or save payload.

## 0.3 — 2026-11-06

- Adds Violent Storm (ver EAC), confirmed working on Pocket, with original-data
  ROM builder, independent save/settings and matching menu preset.
- Fixes horizontal sprite gaps and incomplete sprites in the final demo scene.
- Adapts plasticbugs Gaiapolis 0.3.2 graphics/audio improvements.
- Preserves Gaiapolis, Mystic Warriors and the 0.2.1 intro-name workaround.
- Adds the three-game banner and new Pocket captures.
- Keeps the SD ZIP to used runtime files and one README with required notices;
  corresponding source and ROM builders are a separate download.
- Gateware remains byte-identical to the tested private candidate; no original
  game ROM, program, graphics, EEPROM or save is patched.

## 0.2.1 — 2026-10-24

- Mystic Warriors: scene-specific compatibility workaround removes lingering red
  ninja names after the portrait presentation. Portrait names and normal captions
  remain visible. Original game data is not patched.
- Pocket testing confirms the fix on Pocket and continued normal operation of both
  Mystic Warriors and Gaiapolis. Uses the unchanged tested intro01 bitstream;
  release version and packaging metadata become 0.2.1.
- Public source includes the exact fitted RTL and the enabled project macro;
  the reusable module parameter still defaults off. Added component test sources.
- Centered banner and screenshots, with actual Pocket before/after captures and
  an explanation of the workaround's scope.
- ROM-free complete SD package, original-ROM builders, corresponding source,
  checksums and all inherited license notices. Existing saves are preserved.

Only Gaiapolis EAF and Mystic Warriors EAA are playable. Violent Storm remains
next. No new full playthrough, Analogizer or high-score qualification is claimed.
See [intro workaround](docs/INTRO_WORKAROUND.md) and [validation](docs/VALIDATION.md).

## 0.2.0 — 2026-10-24

Published [0.2.0](https://github.com/mmmax4/openFPGA-Konami-PreGX/releases/tag/v0.2.0)
uses the unchanged M2 Pocket04 hardware tested on Pocket. The project retains
its GPL license and original component-specific notices. The original verified
draft archives are unchanged; the release page records current availability
where their preparation-time documents still refer to draft status.

- Playable: **Gaiapolis (ver EAF)** and **Mystic Warriors (ver EAA)**, selected
  through one shared menu. Other family games remain planned; Violent Storm is next.
- Separate per-game EEPROM settings and saves, Test/Service button assignments
  initially Unassigned, board DIP switches and pause in the core-options menu.
- Mystic Warriors fill-screen option; Gaiapolis vertical presentation retained.
- Earlier Mystic audio distortion, intro lettering and split-white transition
  fixes are retained. Known issue: the five ninja names can remain red after
  their portrait presentation.
- Updated banner shows only the two playable games; original positions are
  reserved for later supported games. Pocket screenshots remain in the README.
- ROM-free package prepared with both ROM builders, inverse checks, notices
  and corresponding source. No game ROM, factory EEPROM dump or save is bundled.

Only release labels and packaging metadata use the number 0.2.0; Pocket04
remains the technical identifier for the tested circuit. No new fit or physical
Analogizer qualification is claimed. See [validation scope](docs/VALIDATION.md)
and [licensing](LICENSING.md).

## Development history

### M2 Pocket04 — historical source snapshot

- Mystic sprite-copy timing aligned with the reviewed blanking/enable trigger.
- K055555/K054338 brightness integrated before alpha; shadows remain separate.
- Existing three-stage RGB latency retained with a fitted brightness pipeline.
- Pocket feedback: stable operation; ninja-name residue remains open.

### Earlier development

- Gaiapolis baseline retained while adding playable Mystic Warriors.
- Separate game selection, settings/saves, physical DIP switches and controls.
- Optional Test/Service assignments and Pocket-menu freeze/resume.
- Mystic music, lettering and split-white intro fixes; fill-screen option.
- Shared memory/renderer work, user banner and Arcade Multi presentation.

Violent Storm is next; the remaining family profiles are planned.
