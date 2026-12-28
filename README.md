# Maxwell

Makes a Google Pixel and a Mac work together: SMS and RCS in a native Mac app, filtered phone
notifications, a shared clipboard, and phone calls on the Mac.

The plan: https://claude.ai/artifact/K3xSJZYxGVmtjRjwRDixZ6

## Hard rule

Nothing in this project may disconnect the Mac's Bluetooth keyboard or mouse, at any stage,
tests included. Anything that takes over the Mac's built-in Bluetooth radio is ruled out.

## Layout

- `agent/` is the program that runs on the Pixel as the shell user, started over adb.
- `mac/` is `maxwell`, the Mac's command line tool.
- `docs/maxwell/designs/` holds the designs, starting with [calls](docs/maxwell/designs/calls.mdx).
- `spikes/` holds throwaway experiments that settle technical unknowns before the real apps.

## Calls on the Mac

`maxwell` sits in the Mac's menu bar. When the Pixel rings it shows the caller, with Answer and
Decline. A call that is active on the Pixel plays on the Mac's speakers, and the Mac's microphone
goes into the call.

1. On the Pixel, turn on Developer options and USB debugging (or Wireless debugging, paired with
   the Mac), and check that `adb devices` lists it as `device`.
2. Build the agent: `agent/build.sh` (needs a JDK and an Android SDK in `ANDROID_HOME`).
3. Build the Mac app, `mac/build-app.sh`, and leave it running:
   `mac/build/Maxwell.app/Contents/MacOS/maxwell --agent agent/build/maxwell-agent.jar`.
   Allow its notifications when macOS asks, and set their style to Alerts in System Settings,
   so that a ringing call stays on screen with its buttons.
4. Make a call on the Pixel, or answer one from the Mac. Stop `maxwell` from its menu, or with
   Control-C.

macOS asks once to let the terminal use the microphone.
