#!/bin/sh
# Android: with the test app running (after its self-test), turns the phone's ringer off and on
# again and checks that the sound output follows (the app logs FEATHERAUDIO_OUTPUT lines).
mode() { adb shell dumpsys audio | grep -iE "^ *- mode \((internal|external)\)" | tr -d '\r' | tr '\n' ' '; }
is() { case "$(mode)" in *"(external) = $1"*) return 0 ;; esac; return 1; }
ringer() { # off | on: whatever this Android understands
  echo "-- ringer $1"
  if [ "$1" = on ]; then
    adb shell cmd notification set_dnd off; adb shell cmd audio set-ringer-mode NORMAL; sleep 1; echo "$(mode)"; return
  fi
  adb shell cmd audio set-ringer-mode SILENT; sleep 1; is NORMAL || { echo "set-ringer-mode: $(mode)"; return; }
  # total silence (do not disturb) turns the ringer to silent too
  for d in none alarms priority; do
    adb shell cmd notification set_dnd $d; sleep 1; echo "set_dnd $d: $(mode)"; is NORMAL || return
  done
  # the volume panel's own way: ring volume down to the end
  adb shell input keyevent KEYCODE_HOME; sleep 1
  for k in 1 2 3 4 5 6 7 8 9; do adb shell media volume --stream 2 --adj lower; done; sleep 1; echo "volume: $(mode)"
}
check() {
  sleep 2
  adb logcat -d -s ReactNativeJS:I | grep FEATHERAUDIO_OUTPUT | tail -3
  adb logcat -d -s ReactNativeJS:I | grep FEATHERAUDIO_OUTPUT | tail -1 | grep -q "$1"
}
echo "before: $(mode)"
ringer off
check "silenced silenced=true" || { echo "FAIL: the output did not follow the ringer"; adb shell cmd notification help | grep -i dnd; adb shell dumpsys audio | grep -i -A12 "ringer mode" | head -40; exit 1; }
ringer on
check "silenced=false" || { echo "FAIL: the output did not come back"; exit 1; }
echo "PASS: the output follows the ringer"
