# messages-pairing

A throwaway test. It answers what [the messages design](../../docs/maxwell/designs/messages.mdx) can't know from
reading [libgm](https://github.com/mautrix/gmessages)'s source:

> Can a Mac app pair with Google Messages from a web view of its own, and how fast does the phone take a hundred changes in a row?

`window.swift` opens Google's sign-in and shows the emoji to tap on the Pixel. `helper/` is a Go program that pairs
through libgm, measures and unpairs.

## Safety

- The web view keeps nothing: it forgets the Google session when the window closes. The helper holds the session in
  memory, never on disk, and unpairs before it ends.
- It sends no message. It changes one conversation, between unread and read: an SMS one, which has no read receipts,
  that was already read. It ends as read.
- The log, `~/Library/Logs/maxwell-messages-pairing.log`, holds counts, times and errors, and no message, name or number.
- Bluetooth plays no part.

## Run it

1. Run `./build.sh`.
2. Open `build/Messages pairing test.app`.
3. Sign in with the Google account that the Pixel's Messages uses, with its password. Passkeys don't work in a web view:
   where Google asks for one, choose "Try another way".
4. With the Pixel unlocked, tap the emoji that the window shows.
5. Wait for "Done", then click Unpair and Quit.

## Result

**Both runs, 29 December 2026.** Pairing from the app's own web view works, and the phone takes a hundred changes in a row.

| What | How it went |
| --- | --- |
| Pairing | 23 and 24 seconds from the sign-in to the end, with Google's check of the browser and the emoji |
| The website, open in another window | Stayed signed in, and wasn't asked to pair again. The phone told of no change of the active session |
| Listing conversations, 100 a page | 6 seconds a page |
| Listing the spam folder, 100 a page | 4.5 and 7.5 seconds a page |
| Listing the contacts, a few hundred | 3.7 seconds |
| Reading 50 messages of a conversation | 0.6 to 0.7 seconds in the middle of 20, 0.9 at the slowest |
| A hundred changes, one after another | 57 seconds: 0.56 in the middle, 1 at the slowest. None was refused |
| Fifty changes, five at a time | 6.1 seconds, over four times as fast. None was refused |
| Marking a conversation read | The phone gives no answer to it, and showed it after 3.1 seconds in the middle of 10, 3.6 at the slowest |

In the first run the phone didn't show a conversation as read within 10 seconds, twice, though it was marked the same way. That was probably an old SMS conversation that was later found unread on the phone, with no messages in it: marking read names the last message, and the phone no longer has it. The second run then used another conversation. So the helper asks the phone after it marks one, and says so when the phone still shows it as unread.
