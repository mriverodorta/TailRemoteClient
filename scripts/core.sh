# Source this file after creating a private build directory named work.
# Build the Swift package as a static library without requiring Xcode.
core_sources=(Packages/TailRoveCore/Sources/TailRoveCore/*.swift)
core_module=(-I "$work" -L "$work" -lTailRoveCore)
compile_core() {
    swiftc -parse-as-library -module-name TailRoveCore -swift-version 6 -warnings-as-errors \
        -target arm64-apple-macosx14.0 -module-cache-path "${VIEWER_MODULE_CACHE:-$work/modules}" \
        -whole-module-optimization -emit-module -emit-module-path "$work/TailRoveCore.swiftmodule" \
        -emit-library -static -o "$work/libTailRoveCore.a" "$@" "${core_sources[@]}"
}
