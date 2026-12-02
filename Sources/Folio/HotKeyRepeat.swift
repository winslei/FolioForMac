import Foundation

@MainActor
final class HotKeyRepeat {
    private var pressed: Set<ReaderAction> = []
    private var repeating: ReaderAction?
    private var task: Task<Void, Never>?

    func press(_ action: ReaderAction, delay: Duration, interval: Duration,
               perform: @escaping (Bool) -> Void) {
        guard pressed.insert(action).inserted else { return }
        perform(false)
        guard action != .visibility else { return }

        stopPaging()
        repeating = action
        task = Task {
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                perform(true)
                try? await Task.sleep(for: interval)
            }
        }
    }

    func release(_ action: ReaderAction) {
        pressed.remove(action)
        if repeating == action { stopPaging() }
    }

    func stopPaging() {
        task?.cancel()
        task = nil
        repeating = nil
    }

    func reset() {
        stopPaging()
        pressed.removeAll()
    }
}
