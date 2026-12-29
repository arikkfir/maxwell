/// Reloader runs a load again if it is asked for during one, so that a burst of changes costs two loads and the last one
/// sees them all.
@MainActor
final class Reloader {
    private var isRunning = false
    private var isDue = false

    func request(_ load: @escaping @MainActor () async -> Void) {
        isDue = true
        guard !isRunning else { return }
        isRunning = true
        Task {
            while isDue {
                isDue = false
                await load()
            }
            isRunning = false
        }
    }
}
