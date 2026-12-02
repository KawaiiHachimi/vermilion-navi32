#!/bin/sh
# SPDX-License-Identifier: MIT OR GPL-2.0-only
# Build into this component's build/ directory, including the intermediate object files.
exec python3 "$(dirname "$0")/../../scripts/build/kexts.py" boot --source-build "${1:?usage: build.sh <MacKernelSDK>}"
