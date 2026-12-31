#!/usr/bin/env python3
"""Prints a deterministic build timestamp (Unix seconds) for GN.

Chromium's default official-build timestamp script needs files from a full
Chromium checkout (chrome/VERSION), which do not exist in the standalone V8
tree used for Electron-compatible builds. The value only ends up in PE/COFF
timestamps on Windows, so a fixed, valid timestamp is sufficient.
"""

print(1700000000)
