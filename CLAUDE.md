# Maxwell

## Versions

Maxwell follows [Semantic Versioning](https://semver.org/): `MAJOR.MINOR.PATCH`, in `CFBundleShortVersionString` of `mac/Info.plist`. Every merge into `main` is a release, so the branch that makes a change raises the version in the same branch:

| Raise | When the branch | Such as |
| --- | --- | --- |
| Patch (0.4.0 → 0.4.1) | Fixes bugs, including a mechanism that exists but works badly | The echo removal let the caller's voice break up |
| Minor (0.4.1 → 0.5.0) | Adds new behaviour or a feature | Messages on the Mac |
| Major (0.5.0 → 1.0.0) | Breaks compatibility for the user | Re-pairing the Pixel, a significantly changed interface (not a changed or moved button) |

- A branch that does several raises the highest part, and sets the parts after it to 0.
- A branch that changes nothing a user gets, such as docs, tests or jobs only, keeps the version.
- Raise `CFBundleVersion` by one with every version change.
