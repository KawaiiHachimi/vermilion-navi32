#!/bin/sh
# SPDX-License-Identifier: MIT
# Record the real kernel compiler invocations for clangd. Generated index-only headers
# live under build/clangd. Compilation and linking use a disposable output directory.
#   MKSDK=... LILU=/path/to/Lilu.kext ASIC=navi32 sh scripts/dev/compile-commands.sh
set -eu
: "${MKSDK:?set MKSDK to a MacKernelSDK checkout (docs/BUILD.md)}"
ROOT=$(cd "$(dirname "$0")/../.." && pwd -P)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
INDEX_LOG="$T/commands.jsonl"
INDEX_CC=$(command -v clang)
INDEX_CXX=$(command -v clang++)
INDEX_HEADERS="$ROOT/build/clangd"
INDEX_KERNEL_OUT="$T/kernel"
export INDEX_LOG INDEX_CC INDEX_CXX INDEX_HEADERS INDEX_KERNEL_OUT
cat > "$T/bin/clang" <<'SHIM'
#!/bin/sh
set -eu
case "${0##*/}" in clang++) cc=$INDEX_CXX ;; *) cc=$INDEX_CC ;; esac
"$cc" "$@"
python3 -I - "$cc" "$@" <<'PY'
import json, os, shutil, sys, tempfile
from pathlib import Path

args = sys.argv[1:]
if "-c" in args:
    for i, arg in enumerate(args[:-1]):
        if arg == "-o":
            args[i + 1] = os.devnull
        # kexts.py generated the firmware header inside its disposable workspace.
        # Keep that exact input discoverable when clangd runs after the build.
        if (arg == "-I" and Path(args[i + 1]).parent == Path(os.environ["INDEX_KERNEL_OUT"]).resolve()
                and Path(args[i + 1], "phx_c3_image.inc").is_file()):
            header = Path(args[i + 1], "phx_c3_image.inc")
            dest = Path(os.environ["INDEX_HEADERS"], "boot")
            dest.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=dest, delete=False) as f:
                tmp = Path(f.name)
            try:
                shutil.copyfile(header, tmp)
                tmp.replace(dest / header.name)
            finally:
                tmp.unlink(missing_ok=True)
            args[i + 1] = str(dest)
    src = args[args.index("-c") + 1]
    record = {"directory": os.getcwd(), "file": os.path.abspath(src), "arguments": args}
    with open(os.environ["INDEX_LOG"], "a") as log:
        print(json.dumps(record), file=log)
PY
SHIM
chmod +x "$T/bin/clang"
ln "$T/bin/clang" "$T/bin/clang++"
export PATH="$T/bin:$PATH"
if ! VERMILION_OUT="$INDEX_KERNEL_OUT" python3 "$ROOT/scripts/build/kexts.py" >"$T/kernel.log" 2>&1; then
    echo "compile-commands: kernel build incomplete" >&2
    tail -3 "$T/kernel.log" >&2
fi
if [ -n "${LILU:-}" ]; then
    # Trust's real generated list takes precedence. A fallback for clangd stays
    # outside the source directory, so a driver build never picks it up.
    trust_headers="$INDEX_HEADERS/trust"
    if [ ! -f "$ROOT/src/vermilion-trust/phxtrust_list.inc" ]; then
        mkdir -p "$trust_headers"
        stub=$(mktemp "$trust_headers/.stub.XXXXXX")
        printf '%s\n' '// Index-only empty trust list' 'static const uint8_t kPhxTrustList[][20] = {{0}};' \
            'static const char *const kPhxTrustNames[] = {"stub"};' 'static constexpr size_t kPhxTrustCount = 0;' > "$stub"
        mv -f "$stub" "$trust_headers/phxtrust_list.inc"
    fi
    if ! TRUST_BUILD_DIR="$T/trust" TRUST_INCLUDE_DIR="$trust_headers" \
        sh "$ROOT/src/vermilion-trust/build.sh" "$MKSDK" "$LILU" >"$T/trust.log" 2>&1; then
        echo "compile-commands: trust build incomplete" >&2
        tail -3 "$T/trust.log" >&2
    fi
else
    echo "compile-commands: set LILU to include VermilionTrust" >&2
fi
python3 -I - "$INDEX_LOG" "$ROOT/compile_commands.json" <<'PY'
import json, os, sys, tempfile
from pathlib import Path
log, dest = map(Path, sys.argv[1:])
if not log.is_file():
    sys.exit("compile-commands: no compiler invocations recorded")
records = {}
for line in log.read_text().splitlines():
    row = json.loads(line)
    records[row["file"]] = row
with tempfile.NamedTemporaryFile(mode="w", dir=dest.parent, delete=False) as f:
    json.dump(list(records.values()), f, indent=1)
    f.write("\n")
os.replace(f.name, dest)
print(f"{dest.name}: {len(records)} files")
PY
