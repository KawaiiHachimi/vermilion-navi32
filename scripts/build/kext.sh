#!/bin/sh
# SPDX-License-Identifier: MIT
# Compatibility entry for the boot kext. kexts.py without arguments builds the matched pair.
exec python3 "$(dirname "$0")/kexts.py" boot
