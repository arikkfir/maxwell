import AppKit
import CryptoKit
import MaxwellUpdates
import Security

/// Updater keeps an installed release of Maxwell at the newest one published. When Maxwell starts and every
/// hour after, it reads the newest release's description; when that is another commit than its own, it
/// downloads the disk image, checks its hash and Apple's signature for the owner's team, puts the new app in
/// place of the running one and asks main to start it again. It waits while the phone rings or has a call.
/// A build made outside a release, signed with a key of the Mac's own, never updates: to macOS a release is
/// another app, and the owner would grant Maxwell's permissions again. Its menu item turns it off. Everything
/// here runs on the main thread, except the download and the checks, which run on its own queue.
final class Updater: NSObject {
    /// The menu's switch. Maxwell's menu shows it.
    let menuItem = NSMenuItem(title: "Update Automatically", action: #selector(toggleAutomatic), keyEquivalent: "")
    private static let automaticKey = "updatesAutomatically"
    private static let checkIntervalSeconds = 3600.0
    // Long enough for the phone's link to settle after a start, so the first check never competes with it.
    private static let firstCheckDelaySeconds = 60.0
    // Signed by Apple's chain for the owner's Developer ID team (docs/maxwell/designs/releases.mdx). mac/ci.sh checks
    // each release against the same words, so that a release this refuses is never published.
    private static let releaseRequirement =
        "anchor apple generic and identifier \"app.maxwell.mac\" and certificate leaf[subject.OU] = \"9ARDRAN4L7\""
    private let queue = DispatchQueue(label: "maxwell.updater")
    private let onRestart: () -> Void
    private let runningCommit = Bundle.main.object(forInfoDictionaryKey: "MaxwellCommit") as? String ?? ""
    private var checking = false
    // A new app, checked and ready to take the running one's place once no call goes on.
    private var stagedAppURL: URL?

    /// Whether updates come by themselves. On until the owner turns them off, and kept between runs.
    private(set) var automatic: Bool {
        get { UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.automaticKey) }
    }

    /// Whether the phone rings or has a call. An update waits for it to end.
    var callInProgress = false {
        didSet {
            if !callInProgress && oldValue {
                installStagedApp()
            }
        }
    }

    /// onRestart ends this Maxwell once the new one is in its place; main starts the new one as it ends.
    init(onRestart: @escaping () -> Void) {
        self.onRestart = onRestart
        super.init()
        menuItem.target = self
        menuItem.state = automatic ? .on : .off
    }

    /// Whether this Maxwell is a release in a place it may replace itself. It logs why not.
    var updatable: Bool {
        guard InstalledApp.isRunning, !runningCommit.isEmpty else {
            log("No updates: this Maxwell is not an installed app.")
            return false
        }
        let bundlePath = Bundle.main.bundleURL.path
        // Started from its disk image, or moved aside by macOS until it is copied out of a download,
        // Maxwell has no place of its own to update.
        guard !bundlePath.hasPrefix("/Volumes/"), !bundlePath.contains("/AppTranslocation/") else {
            log("No updates: Maxwell runs from \(bundlePath). Drag it into Applications first.")
            return false
        }
        guard Self.runsSignedAsRelease() else {
            log("No updates: this Maxwell was built on this Mac, not published as a release.")
            return false
        }
        guard FileManager.default.isWritableFile(atPath: Bundle.main.bundleURL.deletingLastPathComponent().path) else {
            log("No updates: this Mac's user may not change \(Bundle.main.bundleURL.deletingLastPathComponent().path).")
            return false
        }
        return true
    }

    /// Checks soon, and then every hour, while updates are on.
    func start() {
        guard updatable else {
            menuItem.isHidden = true
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstCheckDelaySeconds) { [weak self] in self?.check() }
        let timer = Timer(timeInterval: Self.checkIntervalSeconds, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func runsSignedAsRelease() -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(releaseRequirement as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return false
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private func check() {
        guard automatic, !checking, stagedAppURL == nil else { return }
        checking = true
        var request = URLRequest(url: Release.latestURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let outcome = Result { () -> Release? in
                if let error { throw error }
                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200, let data else {
                    throw Release.InvalidError(description: "the newest release's description answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                }
                let release = try Release.decode(data)
                return release.isBuilt(from: self.runningCommit) ? nil : release
            }
            switch outcome {
            case .success(nil):
                DispatchQueue.main.async { self.checking = false }
            case .success(let release?):
                log("Release \(release.version) (\(release.commit.prefix(7))) is published; this is \(self.runningCommit). Downloading it.")
                self.download(release)
            case .failure(let error):
                log("Could not learn of a newer Maxwell: \(error)")
                DispatchQueue.main.async { self.checking = false }
            }
        }.resume()
    }

    private func download(_ release: Release) {
        URLSession.shared.downloadTask(with: release.imageURL) { [weak self] downloadedURL, _, error in
            guard let self else { return }
            do {
                if let error { throw error }
                guard let downloadedURL else { throw Release.InvalidError(description: "the download left no file") }
                // The session deletes its file when this returns, so the work happens in a place of Maxwell's own.
                let workURL = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                          appropriateFor: Bundle.main.bundleURL, create: true)
                let imageURL = workURL.appendingPathComponent("Maxwell.dmg")
                try FileManager.default.moveItem(at: downloadedURL, to: imageURL)
                self.queue.async { self.stage(release, imageURL: imageURL, workURL: workURL) }
            } catch {
                log("Could not download Maxwell \(release.commit.prefix(7)): \(error)")
                DispatchQueue.main.async { self.checking = false }
            }
        }.resume()
    }

    private func stage(_ release: Release, imageURL: URL, workURL: URL) {
        do {
            let appURL = try Self.checkedApp(release, imageURL: imageURL, workURL: workURL)
            log("Maxwell \(release.commit.prefix(7)) is checked and ready.")
            DispatchQueue.main.async {
                self.checking = false
                self.stagedAppURL = appURL
                self.installStagedApp()
            }
        } catch {
            log("Will not update to Maxwell \(release.commit.prefix(7)): \(error)")
            // A file it found wrong is never kept, and one left behind is in a temporary folder macOS empties itself.
            _ = try? FileManager.default.removeItem(at: workURL)
            DispatchQueue.main.async { self.checking = false }
        }
    }

    /// Checks the image's size and hash against its description, copies the app out of it and checks the app's
    /// signature: Apple's chain, Maxwell's identifier and the owner's team. Answers where the copy is.
    private static func checkedApp(_ release: Release, imageURL: URL, workURL: URL) throws -> URL {
        let imageByteCount = try FileManager.default.attributesOfItem(atPath: imageURL.path)[.size] as? Int ?? -1
        guard imageByteCount == release.imageByteCount else {
            throw Release.InvalidError(description: "the image has \(imageByteCount) bytes, not \(release.imageByteCount)")
        }
        let imageSHA256 = try sha256(of: imageURL)
        guard imageSHA256 == release.imageSHA256.lowercased() else {
            throw Release.InvalidError(description: "the image's SHA-256 is \(imageSHA256), not \(release.imageSHA256)")
        }
        // The image's own signature carries Apple's notarization, stapled by mac/ci.sh.
        try checkSignature(of: imageURL, requirement: releaseRequirement + " and notarized", flags: [])
        let mountURL = workURL.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mountURL, withIntermediateDirectories: false)
        try runTool("/usr/bin/hdiutil", ["attach", imageURL.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountURL.path])
        let appURL = workURL.appendingPathComponent("Maxwell.app")
        let copyError = Result { try runTool("/usr/bin/ditto", [mountURL.appendingPathComponent("Maxwell.app").path, appURL.path]) }
        do {
            try runTool("/usr/bin/hdiutil", ["detach", mountURL.path, "-force"])
        } catch {
            // The image stays attached until the Mac restarts; the copy is what counts.
            log("Could not detach the update's image: \(error)")
        }
        try copyError.get()
        try checkSignature(of: appURL, requirement: releaseRequirement,
                           flags: SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))
        return appURL
    }

    private static func sha256(of fileURL: URL) throws -> String {
        let fileHandle = try FileHandle(forReadingFrom: fileURL)
        // Only read: a failed close loses nothing.
        defer { _ = try? fileHandle.close() }
        var hasher = SHA256()
        while let chunk = try fileHandle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func checkSignature(of fileURL: URL, requirement requirementText: String, flags: SecCSFlags) throws {
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var status = SecStaticCodeCreateWithPath(fileURL as CFURL, [], &staticCode)
        if status == errSecSuccess {
            status = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        }
        if status == errSecSuccess, let staticCode, let requirement {
            status = SecStaticCodeCheckValidity(staticCode, flags, requirement)
        }
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            throw Release.InvalidError(description: "\(fileURL.lastPathComponent) is not signed as a release: \(reason)")
        }
    }

    @discardableResult
    private static func runTool(_ toolPath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolPath)
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let output = String(decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Release.InvalidError(description: "\(toolPath) \(arguments.first ?? "") failed with \(process.terminationStatus): \(output)")
        }
        return output
    }

    /// Puts the staged app in the running one's place and restarts, unless a call goes on.
    private func installStagedApp() {
        guard let stagedAppURL, !callInProgress else { return }
        self.stagedAppURL = nil
        let bundleURL = Bundle.main.bundleURL
        let asideURL = stagedAppURL.deletingLastPathComponent().appendingPathComponent("Maxwell-previous.app")
        do {
            // Both moves stay on one volume, so each is a rename, and a failed second one puts the first back.
            try FileManager.default.moveItem(at: bundleURL, to: asideURL)
            do {
                try FileManager.default.moveItem(at: stagedAppURL, to: bundleURL)
            } catch {
                try FileManager.default.moveItem(at: asideURL, to: bundleURL)
                throw error
            }
        } catch {
            log("Could not put the new Maxwell in place: \(error)")
            // Left behind, it is in a temporary folder macOS empties itself.
            _ = try? FileManager.default.removeItem(at: stagedAppURL.deletingLastPathComponent())
            return
        }
        log("Maxwell is updated. Starting the new one.")
        do {
            try startAfterExit(bundleURL)
        } catch {
            // The new Maxwell is in place, and starts at the next login or by hand.
            log("Could not start the new Maxwell: \(error)")
            return
        }
        // The previous app, which the running process no longer needs. Left behind, macOS empties the folder itself.
        _ = try? FileManager.default.removeItem(at: stagedAppURL.deletingLastPathComponent())
        onRestart()
    }

    /// Starts a shell that opens the app once this process has exited: a second Maxwell refuses to run beside the first.
    private func startAfterExit(_ appURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // kill -0 fails once the process is gone, which is the answer it waits for; its message is of no use.
        process.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"",
                             "sh", String(ProcessInfo.processInfo.processIdentifier), appURL.path]
        try process.run()
    }

    @objc private func toggleAutomatic() {
        automatic.toggle()
        menuItem.state = automatic ? .on : .off
        if automatic {
            check()
        }
    }
}
