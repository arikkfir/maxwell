# call-audio-probe

A throwaway test tool. It answers one question on the real Pixel:

> Does Android hand a cellular call's audio, in both directions, to a program that runs as the
> shell user?

If yes, Maxwell carries calls between the Pixel and the Mac over the network, with no Bluetooth
on the Mac at all. `hfp-probe` showed that macOS refuses the Bluetooth voice link.

## How it works

Android 13 added call audio interception for system apps, and the shell user holds its
permission, `CALL_AUDIO_INTERCEPTION`. The probe runs under `app_process` over adb, as scrcpy's
server does. During a call it opens a recorder on the far end's voice and a player into the call,
plays beeps into the call for 15 seconds, and records the far end to a file.

```mermaid
flowchart LR
  far[Far end] <--> modem[Pixel modem]
  modem -- "downlink: far end's voice" --> probe[call-audio-probe, shell user]
  probe -- "uplink: beeps" --> modem
  probe -- "adb" --> mac[Mac: log and recording]
```

## Safety

- It installs nothing and changes no setting. It copies one file to `/data/local/tmp` on the
  phone and removes it, with its recording, when it ends.
- It touches no Bluetooth, on the phone or the Mac.
- On the Mac it writes `~/call-audio-probe.log` and `~/maxwell-downlink.wav`. The recording holds
  the other side's voice: delete it after listening.

## Run it

1. On the Pixel, turn on Developer options and USB debugging, plug it into the Mac and accept
   the prompt.
2. Install adb: `brew install android-platform-tools`.
3. Call the Pixel from another phone and answer it on the Pixel, or start the call first.
4. Run `./run.sh` while the call is up. Listen on the other phone for beeps, and talk into it.
5. Play `~/maxwell-downlink.wav` and send back `~/call-audio-probe.log`.

`./run.sh redirect` also asks Android to silence the Pixel's own earpiece during the test.
`rate=8000` and `seconds=30` change the sample rate and the length.

## Reading the result

| Outcome | Meaning |
| --- | --- |
| The other phone hears beeps | The uplink works: Maxwell can put the Mac's microphone into a call. |
| The recording holds the other side's voice | The downlink works: Maxwell can play a call on the Mac. |
| `downlink is fed by device type 15`, or the recording holds the room around the Pixel | Android fell back to the phone's microphone. The downlink fails. |
| `refused` in a `RESULT` line | Android denied that direction to the shell user on this phone. |

## Build it

`./build.sh` needs a JDK and an Android SDK (`ANDROID_HOME`) with `platforms;android-36` and
`build-tools;36.0.0`. It writes `build/call-audio-probe.jar`.

## Result

Run on 2026-12-28 on a Pixel 11 Pro XL, Android 17 (API 37, build CP4A.261205.008.B2), over adb
through USB, during an outgoing cellular call to a recorded support line.

| Part | Outcome |
| --- | --- |
| `isPstnCallAudioInterceptable` | `true` |
| Downlink | Works. Opened with our own builder, fed by device type 18 (the call), peak level about 22000 of 32767, and the recording plays the far end. |
| Uplink | Opened with our own builder and played to device type 18 (the call). No person listened on the far end, so that the beeps arrived is not confirmed yet. |
| `redirect` | Not exercised. |

Android hands a call's audio to the shell user on this phone. Maxwell's calls are built on this route.
