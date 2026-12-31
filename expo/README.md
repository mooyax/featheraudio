# feather-audio — featheraudio for Expo (iOS / Android)

English | [日本語](README.ja.md)

A local Expo native module that brings the featheraudio engine to React Native apps: fire-and-forget sounds, buses, fades, effects (filters, echo, reverb), simple 3D sound and tracker music, with one JavaScript API on iOS and Android.

- iOS: Swift calls the C API (`ios/featheraudio.h`) and feeds an `AVAudioSourceNode` in `AVAudioEngine`.
- Android: Kotlin calls the C API through JNI (`android/src/main/cpp/featheraudio_jni.c`) and writes to an `AudioTrack` (float, low-latency mode) from its own thread.
- The engine itself is the Rust static library built from `capi/`.

Status: the C API and the JNI bridge are tested on Linux (a C test program and a Java program calling every JNI function). The Swift and Kotlin code has **not yet been built on a device**: please report problems.

## 1. Build the libraries

Only rustup and cargo are needed (no Xcode, no Android NDK: these are static libraries, linked by the app build).

```powershell
powershell -ExecutionPolicy Bypass -File expo\build-mobile.ps1
```

On macOS / Linux: `expo/build-mobile.sh` (features as in `expo/build-mobile.sh xm,ogg,effects`).

To ship less, choose features (see the main README): `-Features "xm,ogg,effects"`.

Output: `android/libs/<ABI>/libfeatheraudio.a` and `ios/FeatherAudioCore.xcframework`.

## 2. Add it to the app

1. Copy this folder into the app's `modules/` folder, e.g. `modules/feather-audio`. Expo autolinking finds `expo-module.config.json`.
2. To load tracker files as assets, add their extensions to Metro (`metro.config.js`): `config.resolver.assetExts.push("mod", "it", "s3m", "xm");`
3. Build the app as usual (`npx expo run:ios`, `npx expo run:android`, `eas build`).

## 3. Use it

```ts
import { Asset } from "expo-asset";
import * as FA from "../modules/feather-audio";

FA.init();

const [pewAsset, songAsset] = await Asset.loadAsync([require("./assets/pew.ogg"), require("./assets/song.xm")]);
const pew = FA.load(pewAsset.localUri!);            // WAV / OGG / MP3 / MOD / IT / S3M / XM
const song = FA.load(songAsset.localUri!);          // modules too: once, unless played with loop

FA.play(pew);                                       // fire and forget
FA.playClocked(performance.now() / 1000, pew);      // rapid fire, evenly spaced

const music = FA.createBus();
const bgm = FA.play(song, { bus: music, loop: true, protect: true, volume: 0 });
FA.fadeVolume(bgm, 0.8, 1.0);

// pause menu: muffle the music
FA.setFilter(FA.bus(music), 0, FA.FilterKind.LowPass, 20000);
FA.setEffectParam(FA.bus(music), 0, FA.Param.FILTER_CUTOFF, 20000);
FA.fadeEffectParam(FA.bus(music), 0, FA.Param.FILTER_CUTOFF, 800, 0.3);

// a cave
FA.setReverb(FA.bus(FA.MAIN_BUS), 0, { roomSize: 0.8 });

// 3D
FA.setListener([0, 0, 0], [0, 0, -1]);
const drone = FA.play(engineSound, { loop: true, position: [10, 0, -5], minDistance: 2, maxDistance: 100 });
FA.setPosition(drone, [x, 0, z]);                   // every frame
```

Long music in OGG / MP3: `FA.stream(uri)` decodes while playing and uses little memory.

## Test app and automatic tests

`example/` is an Expo SDK 57 app with this module in `modules/feather-audio`, as in a game, laid out like a game's audio:

- music (on a music bus): a tracker module (MOD), OGG or MP3 (streamed), volume, muffle (a pause menu), pause, a jingle (a tracker module played once: it stops by itself at the end of the song)
- sound effects (on an effects bus): varied pitch and pan, rapid fire (20 shots and 4 explosions: many loud sounds at once, kept from crackling by the limiter), echo
- 3D (with headphones): a car driving past (Doppler shift), chimes left, in front, right and behind
- everything: reverb, stop all

On start it checks the engine by itself (start, every file loads, sounds play together, the engine clock moves, which means the audio output runs) and shows and logs the result (`FEATHERAUDIO_SELFTEST PASS / FAIL`). Every sound is synthesized by `make-sounds.py` (`sounds/`).

```sh
expo/build-mobile.sh          # Windows: expo\build-mobile.ps1
cd expo/example
./setup.sh                    # Windows: .\setup.ps1
npm install
npx expo run:android          # or npx expo run:ios
```

A real iPhone gets it through EAS Build (preview: a standalone build with the JS inside, internal distribution). `eas-build.ps1` copies the module in and uploads this folder only (`EAS_NO_VCS=1`, following `.easignore` instead of git's ignore rules, which would leave out the module):

```powershell
powershell -ExecutionPolicy Bypass -File expo\build-mobile.ps1
cd expo\example
npm.cmd install
$env:EAS_NO_VCS = "1"; npx.cmd eas-cli init       # once: creates the project in your Expo account
npx.cmd eas-cli device:create                     # if an iPhone is not registered yet
powershell -ExecutionPolicy Bypass -File .\eas-build.ps1          # Android: .\eas-build.ps1 android
```

GitHub Actions (`.github/workflows/mobile.yml`) builds this app on every push for Android (release APK, run on an emulator) and iOS (simulator build, run) and checks the self-test. The APK can be downloaded from the run's page as `featheraudio-test-android` and installs on a real Android phone as it is.

Android keeps assets as resources named without their extension: two assets that differ only in the extension (`hit.ogg` and `hit.wav`) stop the build with "Duplicate resources".

## Notes

- iOS audio session: `init` sets the category, `ambient` by default (mixes with other apps' music and follows the silent switch, which is what most games want). It sets it again when the app comes back to the foreground and after an interruption (a call, Siri), because ad SDKs and video players often change it. After showing an ad, call `FA.setAudioSession()` to be sure. `init({ audioSession: "playback" })` keeps playing with the silent switch on; `"none"` leaves the session to the app.
- Silent mode: on Android too, nothing is heard while the phone is on silent or vibrate, unless `audioSession` is `"playback"` or `"none"`. The sound fades out and back in when the ringer changes, and the engine goes on unheard meanwhile, so music is where it should be.
- Idle: after 10 seconds without a sound the output stops until the next sound, so a quiet game spends no battery on silence. `init({ idleSeconds: 0 })` keeps it on.
- A broken file cannot take the app down: if a sound file makes the player fail, `load` throws, or the sound ends in silence; `status().failures` counts them.
- Background: the sound fades out (0.1 s) before the output pauses, and fades back in (0.25 s) when the app returns, so there is no pop. On Android the AudioTrack and the render thread pause too, so no battery goes on silence. `init({ pauseInBackground: false })` turns this off. The fade uses the master volume: `setMasterVolume` called while away takes effect on return. `shutdown` also fades out briefly first.
- Audio focus (Android) is left to the app.
- `FA.setLimiter(false)` turns off the master limiter (on by default).
- All calls are synchronous and cheap: they only queue a command for the audio thread.
- Handles and source ids are plain numbers. Effect targets are a handle, or `FA.bus(n)` for a bus.
