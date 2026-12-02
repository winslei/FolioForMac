import AppKit
import SwiftData
import XCTest
@testable import Folio

final class ReadingSessionTests: XCTestCase {
    func testHiddenReaderDoesNotReopenAndFrontWindowRestoresLast() throws {
        var session = ReadingSession(bookDigest: "last-book")
        session.show(.reader)
        session.show(.settings)
        session.show(.library)
        session.hide(.reader)
        let data = try JSONEncoder().encode(session)
        let restored = try JSONDecoder().decode(ReadingSession.self, from: data)
        XCTAssertEqual(restored.bookDigest, "last-book")
        XCTAssertEqual(restored.restoreOrder, [.settings, .library])
        XCTAssertFalse(restored.visible.contains(.reader))
    }

    func testStartupVisibilityCanOverrideLastSession() {
        var session = ReadingSession()
        session.show(.library)
        session.show(.reader)
        XCTAssertEqual(session.startupWindow(hasBook: true, visibility: .remember), .reader)
        XCTAssertEqual(session.startupWindow(hasBook: true, visibility: .hidden), .library)
        session.hide(.reader)
        XCTAssertEqual(session.startupWindow(hasBook: true, visibility: .remember), .library)
        XCTAssertEqual(session.startupWindow(hasBook: true, visibility: .shown), .reader)
        XCTAssertEqual(ReadingSession().startupWindow(hasBook: false, visibility: .hidden), .library)
    }

    @MainActor
    func testColdStartPresentsOnlyReaderEvenIfLibraryWasPreviouslyFront() async throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        let previousMenu = app.mainMenu
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer {
            defaults.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
            app.mainMenu = previousMenu
            app.setActivationPolicy(policy)
        }
        let storage = root.appendingPathComponent("Books")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("启动测试.txt")
        try "第一章\n第一页。\n第二章\n第二页。".write(to: source, atomically: true, encoding: .utf8)
        let staged = try Importer.stage(source, in: storage)
        try FileManager.default.moveItem(at: staged.directory, to: storage.appendingPathComponent(staged.digest))
        do {
            let config = ModelConfiguration(url: root.appendingPathComponent("Library.store"))
            let container = try ModelContainer(for: Book.self, configurations: config)
            let book = Book(digest: staged.digest, format: staged.format,
                            metadata: try JSONEncoder().encode(staged.publication))
            container.mainContext.insert(book)
            try container.mainContext.save()
        }
        var session = ReadingSession(bookDigest: staged.digest)
        session.show(.reader)
        session.show(.library)
        defaults.set(try JSONEncoder().encode(session), forKey: "readingSession")

        func start() throws -> (LibraryController, NSWindow, NSWindow) {
            let existing = Set(app.windows.map(ObjectIdentifier.init))
            let controller = try LibraryController(libraryDirectory: root, defaults: defaults)
            controller.start()
            let windows = app.windows.filter { !existing.contains(ObjectIdentifier($0)) }
            return (controller,
                    try XCTUnwrap(windows.first { $0.identifier?.rawValue == "Reader" }),
                    try XCTUnwrap(windows.first { $0.identifier?.rawValue == "Library" }))
        }

        func finish(_ controller: LibraryController, _ reader: NSWindow, _ library: NSWindow) {
            controller.beginTermination()
            for window in [reader, library] {
                window.contentView = nil
                window.close()
            }
            controller.shutDown()
            NSWindow.removeFrame(usingName: "Folio-\(root.lastPathComponent)-Library")
        }

        func waitForReader(_ reader: NSWindow, _ library: NSWindow) async throws {
            for _ in 0..<300 {
                XCTAssertFalse(library.isVisible)
                if reader.isVisible { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(reader.isVisible)
            XCTAssertFalse(library.isVisible)
        }

        do {
            let (controller, reader, library) = try start()
            defer { finish(controller, reader, library) }
            XCTAssertFalse(reader.isVisible, "Wait for the first layout before showing the reader")
            try await waitForReader(reader, library)
        }
        let persisted = try XCTUnwrap(defaults.data(forKey: "readingSession"))
        XCTAssertTrue(try JSONDecoder().decode(ReadingSession.self, from: persisted).visible.contains(.reader))

        do {
            let (controller, reader, library) = try start()
            defer { finish(controller, reader, library) }
            try await waitForReader(reader, library)
            controller.toggleReader()
            XCTAssertFalse(reader.isVisible)
        }

        do {
            let (controller, reader, library) = try start()
            defer { finish(controller, reader, library) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(reader.isVisible)
            XCTAssertFalse(library.isVisible)
        }
    }

    @MainActor
    func testFirstLaunchOfAccessoryApplicationOpensLibrary() async throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        let existing = Set(app.windows.map(ObjectIdentifier.init))
        let menu = app.mainMenu
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        app.setActivationPolicy(.accessory)
        defer {
            defaults.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
            app.mainMenu = menu
            app.setActivationPolicy(policy)
        }
        let controller = try LibraryController(libraryDirectory: root, defaults: defaults)
        controller.start()
        let windows = app.windows.filter { !existing.contains(ObjectIdentifier($0)) }
        defer {
            controller.beginTermination()
            for window in windows {
                window.contentView = nil
                window.close()
            }
            controller.shutDown()
            NSWindow.removeFrame(usingName: "Folio-\(root.lastPathComponent)-Library")
        }
        let library = try XCTUnwrap(windows.first { $0.identifier?.rawValue == "Library" })
        let reader = try XCTUnwrap(windows.first { $0.identifier?.rawValue == "Reader" })
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(library.isVisible)
        XCTAssertFalse(reader.isVisible)
    }

    func testReaderFrameRoundTripAndDisconnectedDisplay() throws {
        let main = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let external = CGRect(x: 1280, y: 0, width: 1920, height: 1080)
        let frame = CGRect(x: 2770, y: 100, width: 530, height: 460)
        let encoded = try JSONEncoder().encode(ReadingSession(readerFrame: frame))
        let saved = try XCTUnwrap(JSONDecoder().decode(ReadingSession.self, from: encoded).readerFrame)
        XCTAssertEqual(saved, frame)
        XCTAssertEqual(ReaderWindowPlacement.visibleFrame(for: saved,
                                                          displays: [main, external], fallback: main), frame)
        XCTAssertEqual(ReaderWindowPlacement.visibleFrame(for: saved, displays: [main], fallback: main),
                       CGRect(x: 750, y: 100, width: 530, height: 460))
        let legacy = Data(#"{"visible":["Reader"],"front":"Reader"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ReadingSession.self, from: legacy).readerFrame)
    }

    @MainActor
    func testReaderIgnoresTitleBarDoubleClickButKeepsContentClick() throws {
        _ = NSApplication.shared
        let window = ReaderWindow(contentRect: CGRect(x: 0, y: 0, width: 490, height: 360),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let centerX = window.frame.width / 2
        let titlePoint = CGPoint(x: centerX, y: window.contentLayoutRect.maxY + 2)
        let textPoint = CGPoint(x: centerX, y: window.contentLayoutRect.midY)
        func click(_ point: CGPoint, count: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: count, pressure: 1))
        }

        XCTAssertTrue(window.blocksTitlebarDoubleClick(try click(titlePoint, count: 2)))
        XCTAssertFalse(window.blocksTitlebarDoubleClick(try click(titlePoint, count: 1)))
        XCTAssertFalse(window.blocksTitlebarDoubleClick(try click(textPoint, count: 2)))
        window.titlebarAppearsTransparent = true
        XCTAssertFalse(window.blocksTitlebarDoubleClick(try click(textPoint, count: 2)))
    }

    @MainActor
    func testAppKitRestoresSavedWindowPositionAndSize() throws {
        _ = NSApplication.shared
        let name = "Folio-Frame-Test-" + UUID().uuidString
        defer { NSWindow.removeFrame(usingName: name) }
        let screen = try XCTUnwrap(NSScreen.main)
        let expected = NSRect(x: screen.visibleFrame.minX + 30, y: screen.visibleFrame.minY + 40,
                              width: 495, height: 370)
        let style: NSWindow.StyleMask = [.titled, .resizable, .fullSizeContentView]
        let initial = NSWindow(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
        initial.setFrame(expected, display: false)
        initial.saveFrame(usingName: name)

        let reopened = NSWindow(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
        XCTAssertTrue(reopened.setFrameUsingName(name))
        XCTAssertEqual(reopened.frame, expected)
    }
}
