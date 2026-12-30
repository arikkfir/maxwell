import Foundation

/// ItemMover moves a file or a folder. FileManager is one; tests give one that fails when told to.
public protocol ItemMover {
    func moveItem(at sourceURL: URL, to destinationURL: URL) throws
}

extension FileManager: ItemMover {}

/// AppSwap puts a new app in the place of the installed one, so that the place never stays empty: the installed app
/// moves aside, the new one takes its place, and when that fails the installed app moves back.
public enum AppSwap {
    public enum Outcome {
        /// The new app is in place; the previous one is at the aside address.
        case swapped
        /// Nothing changed: the installed app is in its place.
        case unchanged(Error)
        /// The installed app could not be put back, and is still at the aside address. Nothing may delete it.
        case stranded(placeError: Error, restoreError: Error)
    }

    public static func swap(installedURL: URL, stagedURL: URL, asideURL: URL, mover: ItemMover = FileManager.default) -> Outcome {
        do {
            try mover.moveItem(at: installedURL, to: asideURL)
        } catch {
            return .unchanged(error)
        }
        do {
            try mover.moveItem(at: stagedURL, to: installedURL)
            return .swapped
        } catch let placeError {
            do {
                try mover.moveItem(at: asideURL, to: installedURL)
                return .unchanged(placeError)
            } catch {
                return .stranded(placeError: placeError, restoreError: error)
            }
        }
    }
}
