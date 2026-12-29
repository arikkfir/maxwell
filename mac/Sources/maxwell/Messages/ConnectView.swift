import MaxwellMessages
import SwiftUI

/// ConnectView connects Maxwell to the Pixel's messages: what that means, Google's sign-in, and the emoji to tap.
struct ConnectView: View {
    let pairingFlow: PairingFlow

    var body: some View {
        Group {
            if let pairing = pairingFlow.pairing {
                PairingView(pairing: pairing, pairingFlow: pairingFlow)
            } else {
                explanation
            }
        }
        .frame(minWidth: 620, maxWidth: .infinity, minHeight: 560, maxHeight: .infinity)
    }

    private var explanation: some View {
        VStack(spacing: 22) {
            Image(systemName: "message.fill").font(.system(size: 52)).foregroundStyle(.green)
            Text("Your Pixel's messages, on this Mac").font(.title.bold())
            VStack(alignment: .leading, spacing: 14) {
                point("person.badge.key", "Sign in to Google here, once, and tap an emoji on the Pixel. Maxwell then joins Google Messages the way its website does.")
                point("internaldrive", "The messages are kept on this Mac, and its session with Google in the Keychain.")
                point("exclamationmark.triangle.fill", """
                    Google doesn't allow this: Maxwell uses an interface that Google made for its own website alone, which goes against its terms. \
                    No report of an account suspended for it was found, but that can't be ruled out. It is your account, so decide for yourself.
                    """, color: .orange)
            }
            .frame(maxWidth: 460)
            Button("Connect the Pixel…") { pairingFlow.start() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(32)
    }

    private func point(_ symbolName: String, _ text: String, color: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbolName).foregroundStyle(color).frame(width: 22)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// PairingView is a pairing under way.
private struct PairingView: View {
    let pairing: PairingModel
    let pairingFlow: PairingFlow

    var body: some View {
        VStack(spacing: 0) {
            switch pairing.step {
            case .signIn:
                Text("Sign in with the Google account the Pixel's Messages uses. A passkey does not work in this window: choose \"Try another way\", then your password.")
                    .padding(12)
                if let page = pairingFlow.page {
                    GoogleSignInView(page: page)
                }
            case .askPixel:
                message("Asking the Pixel…", "Keep it unlocked.") { ProgressView() }
            case .tapEmoji(let emoji):
                message("Tap this emoji on the Pixel", "Google Messages asks for it there.") { Text(emoji).font(.system(size: 120)) }
            case .failed(let reason):
                message("That did not work", reason) { Button("Try Again") { pairingFlow.start() } }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { pairingFlow.cancel() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
    }

    private func message(_ title: String, _ detail: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Text(title).font(.title2.bold())
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
            content()
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}
