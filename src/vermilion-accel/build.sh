#!/bin/sh
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Build into this component's build/ directory, including the intermediate object files.
exec python3 "$(dirname "$0")/../../scripts/build/kexts.py" accel --source-build "${1:?usage: build.sh <MacKernelSDK>}"
