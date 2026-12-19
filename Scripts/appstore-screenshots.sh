#!/bin/zsh
# App Store screenshots from the Debug demo screens (no demo strip), en and fr.
# Captures at 6.9" (1320x2868) on a Pro Max simulator, then writes the 6.3" JPEGs
# (1206x2622, no alpha) that App Store Connect asks for into <out dir>/upload.
# Usage: AZPIM_SIM=<simulator UDID> Scripts/appstore-screenshots.sh <AzPim.app, iphonesimulator Debug> <out dir>
set -e
APP=$1; OUT=$2; DEV=${AZPIM_SIM:?set AZPIM_SIM to an iPhone Pro Max simulator UDID}; BID=fr.vincentlauriat.azpim.ios
mkdir -p "$OUT"
xcrun simctl boot $DEV 2>/dev/null || true
xcrun simctl bootstatus $DEV -b >/dev/null
xcrun simctl ui $DEV appearance light
xcrun simctl ui $DEV content_size large
xcrun simctl status_bar $DEV override --time 9:41 --batteryState discharging --batteryLevel 100 --cellularMode active --cellularBars 4 --wifiBars 3 --dataNetwork wifi
xcrun simctl install $DEV "$APP"
xcrun simctl spawn $DEV defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
xcrun simctl spawn $DEV defaults write com.apple.Preferences DidShowContinuousPathIntroduction -bool true
for lang in en fr; do
  for screen in roles detail activate eligible history favoritedetail; do
    xcrun simctl terminate $DEV $BID 2>/dev/null || true
    SIMCTL_CHILD_AZPIM_DEMO=$screen xcrun simctl launch $DEV $BID -AppleLanguages "($lang)" -AppleLocale "$lang" >/dev/null
    sleep 9
    shot="$OUT/$lang-$screen.png"
    xcrun simctl io $DEV screenshot "$shot" >/dev/null
    # A blank screen (app not drawn yet) is about 80 KB, a real one over 200 KB: wait and take it again.
    for try in 1 2 3 4; do
      (( $(stat -f %z "$shot") > 150000 )) && break
      sleep 5
      xcrun simctl io $DEV screenshot "$shot" >/dev/null
    done
    (( $(stat -f %z "$shot") > 150000 )) || { echo "blank screenshot: $shot" >&2; exit 1; }
  done
done
xcrun simctl terminate $DEV $BID 2>/dev/null || true
xcrun simctl status_bar $DEV clear
sips -g pixelWidth -g pixelHeight "$OUT"/*.png | grep -E "pixel" | sort | uniq -c
mkdir -p "$OUT/upload"
for f in "$OUT"/*.png; do
  sips -z 2622 1206 -s format jpeg -s formatOptions 92 "$f" --out "$OUT/upload/$(basename "${f%.png}").jpg" >/dev/null
done
