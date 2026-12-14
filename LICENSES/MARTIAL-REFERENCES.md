# Martial Champion reference sources

MAME 0.289 `mystwarr.cpp` at commit `f34f02505e32c1993c6a782b6814232cbfc74e36`
provides the original ROM declarations for the image builder. Its original
BSD-3-Clause and copyright notices accompany the pinned upstream file fetched
by `scripts/fetch_dependencies.py`. The image builder preserves original ROM data.

The `jlrh/konami-fpga` Martial Champion sources were consulted for video timing
and compositing comparisons. The source reference is credited in the project
and remains subject to its upstream GPL terms.

The inherited Analogizer dependencies retain their separate terms. The
fitted DualShock controller is present in `m5-p07-fit15r1` and its noncommercial
notice still applies. The outstanding redistribution review covers this
bitstream as documented in [Licensing](../LICENSING.md).
