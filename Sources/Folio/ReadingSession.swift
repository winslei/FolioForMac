import Foundation

enum ReaderLaunchVisibility: String, Codable, CaseIterable, Identifiable {
    case remember, shown, hidden
    var id: Self { self }

    var title: String {
        switch self {
        case .remember: return "恢复上次状态"
        case .shown: return "每次显示"
        case .hidden: return "每次隐藏"
        }
    }
}

struct ReadingSession: Codable, Equatable {
    enum Window: String, Codable, CaseIterable {
        case reader = "Reader"
        case library = "Library"
        case contents = "Contents"
        case settings = "Settings"
    }

    var bookDigest: String?
    var visible: Set<Window> = []
    var front: Window?
    var readerFrame: CGRect?

    mutating func show(_ window: Window) {
        visible.insert(window)
        front = window
    }

    mutating func hide(_ window: Window) {
        visible.remove(window)
        if front == window { front = nil }
    }

    func startupWindow(hasBook: Bool, visibility: ReaderLaunchVisibility) -> Window? {
        if hasBook && (visibility == .shown || (visibility == .remember && visible.contains(.reader))) {
            return .reader
        }
        let fallback = restoreOrder.last { $0 != .reader && (hasBook || $0 != .contents) }
        return fallback ?? (hasBook ? nil : .library)
    }

    var restoreOrder: [Window] {
        Window.allCases.filter { visible.contains($0) && $0 != front } +
            (front.flatMap { visible.contains($0) ? $0 : nil }.map { [$0] } ?? [])
    }
}

enum ReaderWindowPlacement {
    static func visibleFrame(for frame: CGRect, displays: [CGRect], fallback: CGRect?) -> CGRect {
        // Keep deliberate edge placement when a useful portion is still on a connected display.
        if displays.contains(where: { screen in
            let overlap = screen.intersection(frame)
            return !overlap.isNull && overlap.width >= min(80, frame.width) &&
                overlap.height >= min(48, frame.height)
        }) { return frame }
        guard let screen = fallback ?? displays.first else { return frame }
        let width = min(frame.width, screen.width)
        let height = min(frame.height, screen.height)
        return CGRect(x: min(max(frame.minX, screen.minX), screen.maxX - width),
                      y: min(max(frame.minY, screen.minY), screen.maxY - height),
                      width: width, height: height)
    }
}
