#!/bin/zsh
# Builds dist/Retorno.app (universal: Apple Silicon + Intel) and signs it.
#
#   ./Scripts/build-app.sh [versão] [--install] [--release]
#
#   --install   copies the app to /Applications and opens it
#   --release   also creates dist/Retorno-<versão>.dmg and .zip
#
# Signing uses $SIGN_IDENTITY when set, then the identity in .signing-identity (not committed), otherwise the first "Developer ID Application" certificate,
# then the first "Apple Development" one, then ad-hoc. Set NOTARY_PROFILE (a profile saved with
# `xcrun notarytool store-credentials`) to notarize; that needs a Developer ID certificate.
set -euo pipefail

project_root="${0:A:h:h}"
version="1.0.0"
install=false
release=false
for arg in "$@"; do
    case "$arg" in
        --install) install=true ;;
        --release) release=true ;;
        *) version="$arg" ;;
    esac
done

dist_dir="$project_root/dist"
app_dir="$dist_dir/Retorno.app"

pick_identity() {
    local kind="$1"
    security find-identity -v -p codesigning | grep "\"$kind" | head -1 | awk '{print $2}'
}
identity="${SIGN_IDENTITY:-}"
[[ -z "$identity" && -f "$project_root/.signing-identity" ]] && identity="$(tr -d '[:space:]' < "$project_root/.signing-identity")"
[[ -z "$identity" ]] && identity="$(pick_identity 'Developer ID Application')"
[[ -z "$identity" ]] && identity="$(pick_identity 'Apple Development')"
[[ -z "$identity" ]] && identity="-"

cd "$project_root"
build_flags=(-c release --arch arm64 --arch x86_64)
swift build "${build_flags[@]}" 2>&1 | grep -v "x86_64 architecture is deprecated" || true
binary="$(swift build "${build_flags[@]}" --show-bin-path)/Retorno"

rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$binary" "$app_dir/Contents/MacOS/Retorno"
sed "s/__VERSION__/$version/g" Packaging/Info.plist > "$app_dir/Contents/Info.plist"
cp Packaging/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"

codesign --force --options runtime --timestamp=none \
    --entitlements Packaging/Retorno.entitlements \
    --sign "$identity" "$app_dir"
codesign --verify --strict "$app_dir"
signer="$(codesign -dvv "$app_dir" 2>&1 | grep -m1 '^Authority=' | cut -d= -f2- || true)"
echo "Assinado com: ${signer:-ad-hoc}"
echo "Criado: $app_dir"

if $release; then
    zip="$dist_dir/Retorno-$version.zip"
    dmg="$dist_dir/Retorno-$version.dmg"
    rm -f "$zip" "$dmg"

    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        ditto -c -k --keepParent "$app_dir" "$zip"
        xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$app_dir"
        rm -f "$zip"
    fi

    stage_dir="$project_root/.build/dmg-root"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir"
    cp -R "$app_dir" "$stage_dir/Retorno.app"
    ln -s /Applications "$stage_dir/Aplicativos"
    hdiutil create -quiet -volname "Retorno" -srcfolder "$stage_dir" -ov -format UDZO "$dmg"
    ditto -c -k --sequesterRsrc --keepParent "$app_dir" "$zip"
    echo "Criados:"
    echo "  $dmg"
    echo "  $zip"
fi

if $install; then
    pkill -x Retorno 2>/dev/null || true
    rm -rf /Applications/Retorno.app
    cp -R "$app_dir" /Applications/Retorno.app
    open /Applications/Retorno.app
    echo "Instalado em /Applications/Retorno.app"
fi
