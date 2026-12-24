#!/bin/zsh
# Makes the App Store build:
#
#   VERSION=1.0.0 scripts/app-store.sh TEAMID "Profile name"           App/Build/store/OpenScreening.pkg, to look at
#   VERSION=1.0.0 scripts/app-store.sh TEAMID "Profile name" upload    and sends it to App Store Connect, where only you see it
#
# It signs with your "Apple Distribution" and "3rd Party Mac Developer Installer" certificates. The upload needs an App Store
# Connect key in ASC_KEY_ID, ASC_ISSUER and ASC_KEY_FILE. The relay that the app uses is read from RELAY_ADDRESS.
set -euo pipefail
cd ${0:h}/..
team=$1 profile=$2 destination=${3:-export} out=App/Build/store id=org.leogaudin.openscreening
: ${VERSION:?} ${RELAY_ADDRESS:?}

(cd App && xcodegen --quiet)
rm -rf $out && mkdir -p $out
# Only the app is signed with the profile, not the package it is built from: that is why the settings go through a file.
cat > $out/signing.xcconfig <<END
CODE_SIGN_IDENTITY = Apple Distribution
DEVELOPMENT_TEAM = $team
OPENSCREENING_PROFILE = $profile
MARKETING_VERSION = $VERSION
CURRENT_PROJECT_VERSION = $(date +%y%m%d%H%M)
END
xcodebuild archive -project App/OpenScreening.xcodeproj -scheme OpenScreening -configuration "App Store" -destination 'generic/platform=macOS' \
  -derivedDataPath App/Build -archivePath $out/OpenScreening.xcarchive -xcconfig $out/signing.xcconfig -quiet RELAY_ADDRESS=$RELAY_ADDRESS

plist=$out/options.plist
plutil -create xml1 $plist
for pair in method=app-store-connect destination=$destination teamID=$team signingStyle=manual \
  "signingCertificate=Apple Distribution" "installerSigningCertificate=3rd Party Mac Developer Installer"; do
  plutil -insert ${pair%%=*} -string ${pair#*=} $plist
done
plutil -insert uploadSymbols -bool true $plist
plutil -insert provisioningProfiles -json "{\"$id\": \"$profile\"}" $plist

key=()
[[ $destination == upload ]] && key=(-authenticationKeyPath $ASC_KEY_FILE -authenticationKeyID $ASC_KEY_ID -authenticationKeyIssuerID $ASC_ISSUER)
# Xcode calls rsync, and stops at Homebrew's.
PATH=/usr/bin:/bin:/usr/sbin:/sbin xcodebuild -exportArchive -archivePath $out/OpenScreening.xcarchive -exportOptionsPlist $plist -exportPath $out $key
