#!/bin/sh
# Build Walk Recorder and install it on the iPad, by cable or over Wi-Fi (30 Nov).
# Over Wi-Fi: the iPad is already paired with this Mac (once by cable), Developer Mode on, same Wi-Fi network,
# unlocked and awake. Xcode's CoreDevice then finds it on the network (transport "localNetwork").
#   ios-walkrec/install.sh            build + install + launch
#   NO_BUILD=1 ios-walkrec/install.sh install the last build
set -e
cd "$(dirname "$0")"
DEV=${DEVICE:-BB3CC1AE-0933-59B3-8229-AB8A1DB1AB3F}       # "KGB iPhone (2)", iPad Pro 11" M4
APP=$HOME/Library/Developer/Xcode/DerivedData/WalkRecorder-ggomvowjzifybseskwlaiifognab/Build/Products/Debug-iphoneos/WalkRecorder.app
if [ "${NO_BUILD:-0}" != 1 ]; then
  out=$(xcodebuild -project WalkRecorder.xcodeproj -scheme WalkRecorder -destination 'generic/platform=iOS' \
    -configuration Debug build -allowProvisioningUpdates 2>&1)
  echo "$out" | grep -E "error:|BUILD" | tail -5
  echo "$out" | grep -q "BUILD SUCCEEDED" || { echo "build failed: nothing installed"; exit 1; }
fi
# wait up to 60 s for the iPad (Wi-Fi discovery can take a few seconds after it wakes)
for i in $(seq 12); do
  t=$(xcrun devicectl device info details --device "$DEV" 2>/dev/null | awk '/transportType/ {print $NF}')
  [ -n "$t" ] && break
  if [ "$i" = 4 ]; then
    # 30 Nov: the iPad was on Wi-Fi (Bonjour + pairing port reachable) but stayed "unavailable" until the Mac's
    # pairing services restarted (they run as this user; launchd starts them again at once)
    echo "restarting the Mac's device pairing services…"
    pkill -x remotepairingd; pkill -x CoreDeviceService; sleep 10
  fi
  echo "waiting for the device (unlock it, same Wi-Fi)…"; sleep 5
done
[ -n "$t" ] || { echo "device not found. Unlock it, check Wi-Fi, or plug the cable in once."; exit 1; }
echo "device connected via: $t"
xcrun devicectl device install app --device "$DEV" "$APP" | tail -1
xcrun devicectl device process launch --device "$DEV" io.yaksha.meenekoscan | tail -1
