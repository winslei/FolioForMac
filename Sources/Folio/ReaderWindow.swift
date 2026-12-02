import AppKit

/// Suppresses the native title-bar double-click action while leaving single clicks
/// and double-clicks delivered to the reader content alone.
final class ReaderWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if blocksTitlebarDoubleClick(event) { return }
        super.sendEvent(event)
    }

    func blocksTitlebarDoubleClick(_ event: NSEvent) -> Bool {
        guard !titlebarAppearsTransparent, Self.isDoubleClick(event) else { return false }
        let point = event.locationInWindow
        guard point.y >= contentLayoutRect.maxY,
              point.y < frame.height, point.x >= 0, point.x < frame.width else { return false }
        for kind in [ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = standardWindowButton(kind), !button.isHidden,
               button.bounds.contains(button.convert(point, from: nil)) { return false }
        }
        return true
    }

    static func isDoubleClick(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .leftMouseDown || event.type == .leftMouseUp else { return false }
        return event.clickCount > 1
    }
}
