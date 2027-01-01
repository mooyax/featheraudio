#!/bin/sh
# Android: with the test app running (after its self-test), turns the phone's ringer off and on
# again and checks that the sound output follows (the app logs FEATHERAUDIO_OUTPUT lines).
mode() { adb shell dumpsys audio | grep -iE "^ *- mode \((internal|external)\)" | tr -d '\r' | tr '\n' ' '; }
ringer() { # off | on: whatever this Android understands
  if [ "$1" = off ]; then m=SILENT; v=0; else m=NORMAL; v=5; fi
  echo "-- ringer $1"
  adb shell cmd audio set-ringer-mode $m
  sleep 1; echo "after set-ringer-mode: $(mode)"
  case "$(mode)" in *"$m"*) return ;; esac
  adb shell cmd media_session volume --stream 2 --set $v
  sleep 1; echo "after ring volume $v: $(mode)"
}
check() {
  sleep 2
  adb logcat -d -s ReactNativeJS:I | grep FEATHERAUDIO_OUTPUT | tail -3
  adb logcat -d -s ReactNativeJS:I | grep FEATHERAUDIO_OUTPUT | tail -1 | grep -q "$1"
}
echo "before: $(mode)"
ringer off
check "silenced silenced=true" || { echo "FAIL: the output did not follow the ringer"; adb shell cmd audio help | head -60; adb shell dumpsys audio | grep -i -A12 "ringer mode" | head -40; exit 1; }
ringer on
check "silenced=false" || { echo "FAIL: the output did not come back"; exit 1; }
echo "PASS: the output follows the ringer"
