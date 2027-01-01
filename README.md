# Maxwell

Makes a Google Pixel and a Mac work together: SMS and RCS in a native Mac app, filtered phone
notifications, a shared clipboard, and phone calls on the Mac.

**[Get Maxwell at getmaxwell.app](https://getmaxwell.app)**: a disk image, signed and notarized, with the steps to
connect the Pixel. It needs a Pixel with Android 13 or later, and a Mac with Apple silicon and macOS 14.4 or later. It
was tested on a Pixel 11 Pro XL with Android 17 and a MacBook Pro with macOS 27. Calls and the clipboard work today,
messages are new and still being tested, and notifications are new and not yet tested. To build it yourself, see
[Building from source](#building-from-source).

The plan, and what works so far: [docs/maxwell/designs/plan.mdx](docs/maxwell/designs/plan.mdx). What is planned: [the issues](https://cobranch.app/kfirs/maxwell/issues).

## Hard rule

Nothing in this project may disconnect the Mac's Bluetooth keyboard or mouse, at any stage,
tests included. Anything that takes over the Mac's built-in Bluetooth radio is ruled out.

## Layout

- `agent/` is the program that runs on the Pixel as the shell user, started over adb.
- `mac/` is `maxwell`, the Mac's menu bar app.
- `messages/` is `maxwell-messages`, the Go program inside the app that holds the Pixel's messages.
- `relay/` is the server at `mcp.getmaxwell.app` through which AI agents reach those messages ([how](relay/README.md)).
- `docs/maxwell/designs/` holds the designs, starting with [calls](docs/maxwell/designs/calls.mdx).
- `spikes/` holds throwaway experiments that settle technical unknowns before the real apps.

## Calls on the Mac

`maxwell` sits in the Mac's menu bar. When the Pixel rings it shows the caller, with Answer and
Decline. A call that is active on the Pixel plays on the Mac's speakers, and the Mac's microphone
goes into the call. Call… in its menu dials a contact of the Pixel's, or a number.
"Take Incoming Calls on This Mac", turned off in the same menu, leaves incoming calls to the Pixel.

## Building from source

1. On the Pixel, turn on Developer options and USB debugging (or Wireless debugging, paired with
   the Mac), and check that `adb devices` lists it as `device`.
2. Once, install Xcode 16 or newer (for Swift 6), Go 1.27 or newer, a JDK and an Android SDK with `platforms;android-36` and `build-tools;36.0.0`,
   and set `ANDROID_HOME` to the SDK.
3. Run `./install.sh`, which builds `/Applications/Maxwell.app` and starts it. `./package.sh` builds
   `mac/.build/Maxwell.dmg` instead, a disk image of the same app for a Mac without this repository. It opens at each
   login from then on, and finds the Pixel by itself, over the cable or Wi-Fi.
4. Make a call on the Pixel, answer one from the Mac, or dial from Call… in the menu.

At its first start macOS asks once to let Maxwell find devices on the local network, which is how it reaches the Pixel over Wi-Fi, once to let it use the microphone, and once to let it control the Mac
(Device Control and Data Access, or Accessibility before macOS 27), which it needs to pause what plays for a call. `./run.sh` runs the same program in
a terminal instead, with its log on screen, for development.

## Messages on the Mac

Messages… in the menu opens the Pixel's SMS and RCS conversations, once Maxwell is connected to Google Messages. That
goes against Google's terms, and the window says so before it connects ([design](docs/maxwell/designs/messages.mdx)).

## Licence

Maxwell is copyright © 2026 [Arik Kfir](https://arikkfir.dev) ([KFIRS](https://kfirs.com)), and free software under the
[GNU Affero General Public License, version 3](LICENSE). Whoever passes on Maxwell, or a work based on it, keeps the
author's attribution in [`NOTICE`](NOTICE). Whoever ships a changed Maxwell, or lets others use one over a network,
shares its source under the same licence.
