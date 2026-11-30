#! /bin/bash
# Builds the iOS plugin (device only) and deploys it as the games.flick plugin.applovinMax
# iphone package in ~/Solar2DPlugins, like src/android/build_games_flick.sh does for Android.
#
# Only libplugin_applovinMax.a is ours. metadata.lua and resources/ (the AppLovinSDK 13.5.0
# framework) are copied unchanged from upstream's v27 package in plugins/2018.3326/iphone, so the
# SDK the app runs is the same as with the stock package. The .a is compiled against the
# headers in src/ios/AppLovinSDK.xcframework (13.6.1), as upstream's v27 build was.
#
# Needs Corona Native set up (~/Library/Application Support/Corona/Native -> the Solar2D install).
# The project's deployment target (11.0) is below what current Xcode accepts, so it is overridden
# to the game's minimum, 15.0.
#
# --package-only: build and package into build/games_flick_output without deploying.
set -e
cd "$(dirname "$0")"

PLUGIN_NAME=applovinMax
DEST=/Users/alanthomson/Solar2DPlugins/games.flick/plugin.$PLUGIN_NAME/iphone
UPSTREAM_ASSETS=../../plugins/2018.3326/iphone
BUILD=build/games_flick
OUT=build/games_flick_output
DEPLOYMENT_TARGET=15.0

rm -rf "$BUILD" "$OUT"
xcodebuild -project Plugin.xcodeproj -target plugin_$PLUGIN_NAME -configuration Release -sdk iphoneos \
    IPHONEOS_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET SYMROOT="$PWD/$BUILD/sym" OBJROOT="$PWD/$BUILD/obj"

LIB="$BUILD/sym/Release-iphoneos/libplugin_$PLUGIN_NAME.a"
if [ ! -f "$LIB" ]; then
    echo "$LIB does not exist."
    exit 1
fi

mkdir -p "$OUT"
cp "$LIB" "$OUT/"
cp "$UPSTREAM_ASSETS/metadata.lua" "$OUT/metadata.lua"
rsync -a --exclude ".DS_Store" "$UPSTREAM_ASSETS/resources" "$OUT/"
grep -q '"plugin_applovinMax"' "$OUT/metadata.lua"
strings "$OUT/libplugin_$PLUGIN_NAME.a" | grep -q "games.flick per-unit fullscreen"

if [ "$1" == "--package-only" ]; then
    echo "packaged (not deployed): $OUT"
    find "$OUT" -maxdepth 4 | sort
    exit 0
fi

if [ -f "$DEST/data.tgz" ]; then
    STAMP=$(date +%Y_%m_%d_%H%M)
    mkdir -p "$DEST/../old/iphone_$STAMP"
    mv "$DEST/data.tgz" "$DEST/../old/iphone_$STAMP/data.tgz"
    if [ -f "$DEST/info.txt" ]; then
        mv "$DEST/info.txt" "$DEST/../old/iphone_$STAMP/info.txt"
    fi
    echo "previous iphone/data.tgz archived to old/iphone_$STAMP"
fi
mkdir -p "$DEST"
(cd "$OUT" && COPYFILE_DISABLE=true tar -czvf data.tgz --exclude=".*" --exclude="*.tgz" *)
mv "$OUT/data.tgz" "$DEST/data.tgz"
cat > "$DEST/info.txt" <<EOF
games.flick build of plugin.applovinMax for iOS, from Flick-Games/com.solar2d-plugin.applovinMax
$(git rev-parse --abbrev-ref HEAD) $(git rev-parse --short HEAD), built $(date +%Y-%m-%d) with $(xcodebuild -version | head -1).
Our libplugin_applovinMax.a; metadata.lua and the AppLovinSDK 13.5.0 framework unchanged from upstream v27.
EOF
echo "deployed: $DEST/data.tgz"
tar -tzf "$DEST/data.tgz"
