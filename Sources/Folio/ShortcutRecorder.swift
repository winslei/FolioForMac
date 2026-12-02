import AppKit
import Carbon
import SwiftUI

struct ShortcutRecorder: NSViewRepresentable {
    let shortcut: ReaderShortcut
    let action: ReaderAction
    let controller: LibraryController

    func makeNSView(context: Context) -> RecorderButton {
        let button = RecorderButton()
        button.bezelStyle = .rounded
        button.setButtonType(.momentaryPushIn)
        button.target = button
        button.action = #selector(RecorderButton.beginRecording)
        return button
    }

    func updateNSView(_ button: RecorderButton, context: Context) {
        button.shortcutTitle = shortcut.displayLabel
        button.setAccessibilityLabel(action.title + "快捷键")
        button.onStart = controller.pauseShortcuts
        button.onFinish = { shortcut in
            controller.resumeShortcuts()
            if let shortcut { controller.applyHotKey(shortcut, for: action) }
        }
    }
}

final class RecorderButton: NSButton {
    var shortcutTitle = "" {
        didSet { if !recording { title = shortcutTitle } }
    }
    var onStart: (() -> Void)?
    var onFinish: ((ReaderShortcut?) -> Void)?
    private var recording = false
    override var acceptsFirstResponder: Bool { true }

    @objc func beginRecording() {
        if recording {
            finish(nil)
        } else if window?.makeFirstResponder(self) == true {
            recording = true
            title = "请按快捷键"
            onStart?()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        if event.keyCode == UInt16(kVK_Escape) {
            finish(nil)
            return
        }
        guard let shortcut = ReaderShortcut(event: event) else {
            title = "请加 ⌘、⌃ 或 ⌥"
            return
        }
        finish(shortcut)
    }

    override func resignFirstResponder() -> Bool {
        if recording { finish(nil) }
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, recording { finish(nil) }
        super.viewWillMove(toWindow: newWindow)
    }

    private func finish(_ shortcut: ReaderShortcut?) {
        recording = false
        title = shortcutTitle
        onFinish?(shortcut)
    }
}

extension ReaderShortcut {
    private static let keys: [Int: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I",
        38: "J", 40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R",
        1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        123: "←", 124: "→", 125: "↓", 126: "↑", 116: "Page Up", 121: "Page Down",
        49: "空格", 36: "Return", 51: "Delete", 48: "Tab", 115: "Home", 119: "End",
        24: "=", 27: "-", 30: "]", 33: "[", 39: "'", 41: ";", 42: "\\", 43: ",", 44: "/", 47: ".", 50: "`",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
        100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
    ]

    private static let modifiers: [(flag: NSEvent.ModifierFlags, carbon: Int, symbol: String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
        (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
    ]

    init?(event: NSEvent) {
        let key = Int(event.keyCode)
        guard Self.keys[key] != nil,
              !event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return nil }
        self.init(modifiers: Self.modifiers.reduce(0) { flags, modifier in
            event.modifierFlags.contains(modifier.flag) ? flags | modifier.carbon : flags
        }, key: key)
    }

    var displayLabel: String {
        Self.modifiers.filter { modifiers & $0.carbon != 0 }.map(\.symbol).joined() +
            (Self.keys[key] ?? "键 \(key)")
    }
}
