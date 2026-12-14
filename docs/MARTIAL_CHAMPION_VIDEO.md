# Martial Champion video on Pocket

These captures show the EAB revision (`mtlchamp`). The MAME images come from an
unpatched 0.289 development build at [`4e1ced5`](https://github.com/mamedev/mame/commit/4e1ced5d6aa4dcc1eea859798a4f3fca63396b0c).
The Pocket images come from the hardware. The runs use different inputs, so
the placement of the fighters and animation timings vary between captures.

## Rachel’s Shadow Attack

The MAME capture shows the large blue area drawn at full opacity. The Pocket
core blends the trail with the scenery underneath while keeping Rachel visible.
The Pocket capture uses the same bitstream as release 0.5.0.

| MAME | Analogue Pocket |
| --- | --- |
| ![Opaque blue trail on the Japanese stage](images/martial-mame-comparison/mame-shadow-attack.png) | ![Railings and buildings visible through Rachel's trail](images/martial-mame-comparison/pocket-shadow-attack.png) |

## Continue countdown

The MAME countdown number masks part of the fighter inside the light beam.
Pocket blends the countdown number with the image below it, so the fighter
remains visible through the digit. The Pocket screenshot comes from the earlier
M5P05 build that first demonstrated the effect. Release 0.5.0 retains it.

| MAME | Analogue Pocket |
| --- | --- |
| ![Continue number masking parts of the fighter in MAME](images/martial-mame-comparison/mame-continue.png) | ![Fighter visible through the Continue number on Pocket](images/martial-mame-comparison/pocket-continue.png) |

## Background and framing

Release 0.5.0 aligns the K056832 scroll data with the background rows it controls.
That fixes missing background lines in the introduction and improves the
alignment of scenery as the stage scrolls. The display is framed so the screen
check grid and Fighter Select fit in the visible area. Jin's lanterns show a
pulsing light effect, with the markings visible in the Pocket capture.

[Capture manifest](images/martial-mame-comparison/manifest.json) · [Pocket gallery](POCKET_0.5.md)
