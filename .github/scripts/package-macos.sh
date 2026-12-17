#!/bin/bash
set -euo pipefail

# Run from the repository root after publishing both self-contained .NET apps.
assets=UotanToolbox/Assets/macOS
plutil -lint "$assets/Info.plist" "$assets/entitlements.plist"
test -s "$assets/dmgbackground.tiff"

# create-dmg can leave a mounted scratch image if it fails to locate its own APFS volume.
# Limit cleanup to the unique staging directory for this architecture.
detach_scratch_images() {
    hdiutil info | awk -v prefix="$1/rw." '
        /^image-path/ { ours = index($0, prefix) != 0 }
        ours && $3 ~ /^\/Volumes\/dmg\./ { print $3 }
    ' | while IFS= read -r volume; do
        hdiutil detach "$volume"
    done
}

for arch in x64 arm64; do
    stage=$(mktemp -d "${RUNNER_TEMP:?}/toolbox-$arch.XXXXXX")
    source_dir="$stage/dmgstage"
    app="$source_dir/UotanToolbox.app"
    bin="$app/Contents/MacOS"
    resources="$app/Contents/Resources"
    mkdir -p "$bin" "$resources"
    cp "$assets/Info.plist" "$assets/PkgInfo" "$app/Contents/"
    cp -RX UotanToolboxNT.Binary/macOS/. "$resources/"
    cp -RX "publish-$arch/." "$bin/"
    lipo "$bin/UotanToolbox" -verify_arch "${arch/x64/x86_64}"

    # Only Mach-O files belong in MacOS. Keep the original tool and data paths via relative links.
    for item in "$bin"/*; do
        if [[ $(file -b "$item") != Mach-O* ]]; then
            mv "$item" "$resources/"
        fi
    done
    for item in "$resources"/*; do
        ln -s "../Resources/${item##*/}" "$bin/"
    done

    cp "$assets/Icon.icns" "$resources/"

    # Sign all native helpers and libraries before sealing the bundle. Only CoreCLR needs JIT.
    find "$app/Contents" -type f ! -path "$bin/UotanToolbox" -print0 |
        while IFS= read -r -d '' item; do
            if [[ $(file -b "$item") == Mach-O* ]]; then
                codesign --force --sign - --timestamp=none "$item"
                codesign --verify --strict --all-architectures "$item"
            fi
        done
    codesign --force --sign - --timestamp=none --options runtime \
        --entitlements "$assets/entitlements.plist" "$app"
    codesign --verify --deep --strict --all-architectures --verbose=1 "$app"

    # Match UotanStudio's drag-to-install window. Keep the link even without Finder.
    ln -s /Applications "$source_dir/Applications"
    dmg="$stage/UotanToolbox_macOS_${arch}_${VERSION:?}.dmg"
    options=(--volname UotanToolbox --filesystem APFS --no-internet-enable --overwrite)
    layout=(
        --background "$assets/dmgbackground.tiff"
        --window-size 664 424 --icon-size 96
        --icon UotanToolbox.app 160 185 --icon Applications 440 185
        --hide-extension UotanToolbox.app
    )
    custom_layout=true
    if ! create-dmg "${options[@]}" "${layout[@]}" "$dmg" "$source_dir"; then
        trap 'detach_scratch_images "$stage"' EXIT
        echo "::warning::Retrying DMG creation with the same Finder layout."
        if ! create-dmg "${options[@]}" "${layout[@]}" "$dmg" "$source_dir"; then
            echo "::warning::Using the default Finder layout without a custom background."
            custom_layout=false
            create-dmg "${options[@]}" --skip-jenkins "$dmg" "$source_dir"
        fi
        detach_scratch_images "$stage"
        trap - EXIT
    fi
    test -s "$dmg"

    # Verify both the mounted app and a copy installed outside the read-only image.
    mkdir "$stage/mount" "$stage/check"
    (
        hdiutil attach -readonly -nobrowse -mountpoint "$stage/mount" "$dmg"
        trap 'hdiutil detach "$stage/mount"' EXIT
        [[ $(readlink "$stage/mount/Applications") == /Applications ]]
        if [[ $custom_layout == true ]]; then
            cmp "$assets/dmgbackground.tiff" "$stage/mount/.background/dmgbackground.tiff"
            test -s "$stage/mount/.DS_Store"
        fi
        codesign --verify --deep --strict --all-architectures --verbose=1 "$stage/mount/UotanToolbox.app"
        cp -RX "$stage/mount/UotanToolbox.app" "$stage/check/"
    )
    installed="$stage/check/UotanToolbox.app"
    codesign --verify --deep --strict --all-architectures --verbose=1 "$installed"
    test -x "$installed/Contents/MacOS/Bin/platform-tools/adb"
    codesign --display --entitlements - --xml "$installed" > "$stage/signed.plist"
    [[ $(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.cs.allow-jit' "$stage/signed.plist") == true ]]
    mv "$dmg" "$RUNNER_TEMP/"
done
