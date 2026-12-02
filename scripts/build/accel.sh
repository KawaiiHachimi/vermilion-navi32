#!/bin/sh
# SPDX-License-Identifier: MIT
# Compatibility entry for the accel kext. kexts.py without arguments builds the matched pair.
exec python3 "$(dirname "$0")/kexts.py" accel
