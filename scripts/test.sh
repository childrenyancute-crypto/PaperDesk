#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PROJECT_DIR/.build/module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$PROJECT_DIR/.build/cache"
cd "$PROJECT_DIR"
if [[ "${1:-}" == "--packaged" ]]; then
    test "$#" -eq 2
    APP="$(cd "$2" && pwd)"
    /usr/bin/codesign --verify --deep --strict "$APP"
    BIN_DIR="$("$PROJECT_DIR/scripts/build.sh" -c release --show-bin-path)"
    READER="$APP/Contents/MacOS/PaperDesk"
    HELPER="$APP/Contents/Helpers/paperdesk-mcp"
    VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
    test "$("$READER" --version)" = "$VERSION"
    test "$("$HELPER" --version)" = "$VERSION"
    command -v node >/dev/null
    command -v python3 >/dev/null
else
    if printf 'import XCTest\n' | swiftc -typecheck -module-cache-path "$CLANG_MODULE_CACHE_PATH" - >/dev/null 2>&1; then
        swift test --disable-sandbox --cache-path "$PROJECT_DIR/.build/cache" -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH" "$@"
    else
        printf 'Command Line Tools: running standalone verification.\n'
        "$PROJECT_DIR/scripts/build.sh"
    fi
    BIN_DIR="$("$PROJECT_DIR/scripts/build.sh" --show-bin-path)"
    READER="$BIN_DIR/PaperDesk"
    HELPER="$BIN_DIR/paperdesk-mcp"
fi
if command -v node >/dev/null 2>&1; then
    node "$PROJECT_DIR/scripts/check-opencode-reading-turn.mjs"
fi
if command -v python3 >/dev/null 2>&1; then
    python3 "$PROJECT_DIR/scripts/check-mcp-stdio.py" "$HELPER"
    python3 "$PROJECT_DIR/scripts/check-floating-question.py" "$READER"
fi
"$BIN_DIR/paperdesk-check" --verify
for check in --self-check --check-equations --check-region-preview --check-responsive-zoom --check-question-bubble --check-stability; do
    "$READER" "$check"
done
