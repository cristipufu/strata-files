#!/usr/bin/env bash
# SwiftBuild can omit the SDK version when the Swift driver invokes Clang to link.
# Give that driver the selected SDK so macOS sees the same SDK that compiled the code.
set -euo pipefail
subcommand=$1
shift
sdk=$(xcrun --sdk macosx --show-sdk-path)
exec swift "$subcommand" -Xswiftc -Xclang-linker -Xswiftc "-isysroot$sdk" "$@"
