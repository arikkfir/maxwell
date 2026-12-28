# hfp-probe

A throwaway test tool. It answers one question on the real MacBook and Pixel:

> Does macOS let a third-party app open the Bluetooth voice link when the Mac acts as a
> hands-free unit, using only Apple's public API?

If yes, Maxwell can carry calls with no extra hardware. If no, the fallback is a dedicated
USB Bluetooth adapter.

## Safety

- It uses the normal macOS Bluetooth stack through the public `IOBluetoothHandsFreeDevice` class.
- It never switches Bluetooth off and never takes over the radio. A Bluetooth keyboard and
  mouse stay connected.
- It installs nothing. It writes one file, `~/hfp-probe.log`.

## Run it

1. Pair the Pixel with the Mac in System Settings, Bluetooth, if it is not paired already.
2. Build (needs the Xcode Command Line Tools, `xcode-select --install`):

   ```sh
   ./build.sh
   ```

3. List paired devices and find the Pixel's address:

   ```sh
   ./hfp-probe
   ```

4. Connect. macOS asks once to let Terminal use Bluetooth.

   ```sh
   ./hfp-probe <address>
   ```

5. Call the Pixel from another phone. Type `answer`, then `sco`. If no `RESULT` line appears,
   also try `tocomputer`.
6. Type `quit`, then send back `~/hfp-probe.log`.

## Reading the result

| Log line | Meaning |
| --- | --- |
| `RESULT: macOS granted the voice link` | The public API works. A `<== NEW` audio device in the list that follows is the call audio. |
| `RESULT: ... still not open` or `reported an error` | macOS declined. Move to the USB adapter route. |
| `Control link connected` but nothing more | Call control works. That alone gives answer, decline, dial and caller ID on the Mac. |

Commands: `sco`, `nosco`, `tocomputer`, `tophone`, `answer`, `hangup`, `dial <number>`, `status`,
`audio`, `at <command>`, `quit`.

## Result

Run on 2026-12-28: MacBook Pro 16" M3 Pro, macOS 27.2.1, against a Pixel 11 Pro XL on Android 17.

| Part | Outcome |
| --- | --- |
| Control link | Works. The Mac sees the ring and the caller's number, answers the call, and reads call state, signal and battery. |
| Voice link asked by the Mac (`sco`) | Refused at once with `0xe00002c7` (`kIOReturnUnsupported`). No audio device appears. |
| Voice link offered by the phone (picking the MacBook on the Pixel's call screen) | No effect. The voice link stays closed. |

macOS does not carry call audio for a third-party hands-free unit through the public API. Call
control through it works.
