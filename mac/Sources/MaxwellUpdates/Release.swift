import Foundation

/// Release is one published release of Maxwell, as its release.json describes it: mac/ci.sh writes one
/// for each, and the newest is copied to latest/. The updater reads it to learn whether a newer Maxwell
/// exists and where its disk image is.
public struct Release: Decodable, Equatable {
    public let version: String
    /// The full name of the commit the release was built from.
    public let commit: String
    public let imagePath: String
    public let imageSHA256: String
    public let imageByteCount: Int

    public init(version: String, commit: String, imagePath: String, imageSHA256: String, imageByteCount: Int) {
        self.version = version
        self.commit = commit
        self.imagePath = imagePath
        self.imageSHA256 = imageSHA256
        self.imageByteCount = imageByteCount
    }

    /// Where every release is published, the bucket that getmaxwell.app lists.
    public static let publishedURL = URL(string: "https://storage.googleapis.com/arikkfir-maxwell/")!
    /// The newest release's description.
    public static let latestURL = URL(string: "latest/release.json", relativeTo: publishedURL)!.absoluteURL

    /// InvalidError says why a release, or a download of one, is not taken.
    public struct InvalidError: Error, CustomStringConvertible {
        public let description: String

        public init(description: String) {
            self.description = description
        }
    }

    /// Reads a release.json, and refuses one whose fields could lead the download anywhere but to
    /// the release's own image in the bucket.
    public static func decode(_ data: Data) throws -> Release {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard release.commit.count == 40, release.commit.allSatisfy(\.isHexDigit) else {
            throw InvalidError(description: "the release names no commit: \(release.commit)")
        }
        guard release.imagePath == "releases/\(release.commit)/Maxwell.dmg" else {
            throw InvalidError(description: "the release's image is not where its commit's is: \(release.imagePath)")
        }
        guard release.imageSHA256.count == 64, release.imageSHA256.allSatisfy(\.isHexDigit) else {
            throw InvalidError(description: "the release's image has no SHA-256: \(release.imageSHA256)")
        }
        guard release.imageByteCount > 0 else {
            throw InvalidError(description: "the release's image is empty")
        }
        return release
    }

    /// The address of the release's disk image.
    public var imageURL: URL {
        URL(string: imagePath, relativeTo: Release.publishedURL)!.absoluteURL
    }

    /// Whether this is the release of the commit that runningCommit abbreviates, as the app names
    /// its own in its Info.plist.
    public func isBuilt(from runningCommit: String) -> Bool {
        !runningCommit.isEmpty && commit.lowercased().hasPrefix(runningCommit.lowercased())
    }
}
