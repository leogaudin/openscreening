#!/bin/zsh
# Makes the disk image for the website:
#
#   scripts/dmg.sh "Developer ID Application" notary     signed, and checked by Apple
#   scripts/dmg.sh                                       only for this Mac, to try it
#
# "notary" is a name under which `xcrun notarytool store-credentials` has kept your Apple sign-in. The relay that the app uses
# is read from RELAY_ADDRESS, the website from SITE_ADDRESS.
set -euo pipefail
cd ${0:h}/..
identity=${1:--} notary=${2:-} out=App/Build/dmg app=App/Build/Build/Products/Release/OpenScreening.app

(cd App && xcodegen --quiet)
xcodebuild build -project App/OpenScreening.xcodeproj -scheme OpenScreening -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath App/Build -quiet CODE_SIGNING_ALLOWED=NO RELAY_ADDRESS="${RELAY_ADDRESS:-}" SITE_ADDRESS="${SITE_ADDRESS:-}"

# Apple only accepts apps with the hardened runtime and a time stamp. Without a certificate there is no time stamp to get.
[[ $identity == - ]] && stamp=--timestamp=none || stamp=--timestamp
codesign --force --options runtime $stamp --entitlements App/OpenScreening.entitlements --sign "$identity" $app

version=$(plutil -extract CFBundleShortVersionString raw $app/Contents/Info.plist) image=$out/OpenScreening-$version.dmg
rm -rf $out && mkdir -p $out
swift scripts/dmg-background.swift $out/background.tiff
uvx --quiet dmgbuild@2.0.0 -s scripts/dmg-layout.py -D app=$app -D background=$out/background.tiff "OpenScreening" $image >/dev/null
codesign --force $stamp --sign "$identity" $image

# What people get is the app inside the image, so that one is checked.
mkdir $out/inside
diskutil image attach --mountOptions nobrowse --readOnly --mountPoint $out/inside $image >/dev/null
codesign --verify --strict --deep $out/inside/OpenScreening.app && works=yes || works=
diskutil eject $out/inside >/dev/null
[[ -n $works ]] || { echo "The signature inside the image is broken."; exit 1; }

if [[ -n $notary ]]; then
  xcrun notarytool submit $image --keychain-profile $notary --wait
  xcrun stapler staple $image
  spctl --assess --type open --context context:primary-signature --verbose $image
fi
echo "$image  $(du -h $image | cut -f1 | tr -d ' ')  sha256 $(shasum -a 256 $image | cut -d' ' -f1)"
