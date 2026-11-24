#!/bin/bash
set -euo pipefail
executable=$1
contents=$2
identity=$3
# Swift can introduce compatibility libraries newer than our deployment target.
# Let Apple's scanner select the required libraries, then sign them before the app.
staging=$(mktemp -d "${TMPDIR:-/tmp}/freeflow-swift-runtime.XXXXXX")
trap 'rm -rf "$staging"' EXIT
mkdir -p "$contents/Frameworks"
xcrun swift-stdlib-tool --copy --scan-executable "$executable" --platform macosx \
    --destination "$staging" --sign "$identity"
# The scanner may retain pre-signing copies; they are not runtime dependencies.
for original in "$staging"/*.dylib.original; do
    if [[ -f "$original" ]]; then rm "$original"; fi
done
# Stage from scratch: repeated scanner runs can prune previously signed copies.
xcrun swift-stdlib-tool --print --scan-executable "$executable" --platform macosx |
    while IFS= read -r library; do
        if [[ ! -s "$staging/$(basename "$library")" ]]; then
            echo "Missing required Swift runtime: $(basename "$library")" >&2
            exit 1
        fi
    done
ditto "$staging" "$contents/Frameworks"
if ! otool -l "$executable" | grep -F 'path @executable_path/../Frameworks ' >/dev/null; then
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$executable"
fi
