# echo-check

A test tool for [KFIRS-896](https://cobranch.app/kfirs/issues/KFIRS-896). It answers, without a phone:

> On these speakers and this microphone, which echo canceller leaves the least of the far end's voice in what Maxwell sends?

```mermaid
flowchart LR
  say[macOS say: a voice] --> speakers[Selected speakers]
  speakers -->|room| mic[Selected microphone]
  mic --> apple[apple.wav: through Apple's voice processing]
  mic --> raw[raw.wav: as the microphone hears it]
  apple --> analyze[analyze/run.sh: SpeexDSP and WebRTC AEC3 offline]
  raw --> analyze
```

## Run it on the Mac

Pick the speakers and microphone in System Settings, set the usual volume, stay quiet, then:

```sh
swift spikes/echo-check/echo-check.swift ~/Development/personal/echo-check/<speakers>
```

It plays about 25 seconds of speech twice: once with Apple's voice processing on, once raw. Each run starts with 3 seconds of silence, which measures the room.

## Compare

On a machine with Docker, over one or more result folders:

```sh
spikes/echo-check/analyze/run.sh <folder>...
```

For each recording it prints how loud the far end's voice still is in what would be sent, and how loud the room is, both in dB against the voice: as recorded, after SpeexDSP as Maxwell runs it, and after WebRTC's AEC3. Echo left near the room's level is gone.
