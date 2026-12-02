import AppKit
import Carbon
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
enum FolioApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = FolioDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class FolioDelegate: NSObject, NSApplicationDelegate {
    private var controller: LibraryController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let controller = try LibraryController(libraryDirectory: nil)
            self.controller = controller
            // Present windows after AppKit has completed its launch activation.
            DispatchQueue.main.async { controller.start() }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "无法打开 Folio 书架"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { controller?.reopen() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        controller?.beginTermination()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutDown()
    }
}

struct ContentsFocus: Equatable {
    var row: Int?
    let request = UUID()
}

@MainActor
final class LibraryController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var books: [Book] = []
    @Published private(set) var selected: Book?
    @Published private(set) var chapter = 0
    @Published private(set) var contentsFocus = ContentsFocus()
    @Published private(set) var importing = false
    @Published var appearance = ReaderAppearance() {
        didSet {
            guard appearance != oldValue else { return }
            if let data = try? JSONEncoder().encode(appearance) {
                defaults.set(data, forKey: "readerAppearance")
            }
            if appearance.clean != oldValue.clean { configureReaderChrome() }
            if appearance.continuous != oldValue.continuous, let selected {
                loadChapter(anchor: selected.anchor)
            } else if appearance.size != oldValue.size || appearance.font != oldValue.font ||
                appearance.ink != oldValue.ink || appearance.lineHeight != oldValue.lineHeight ||
                appearance.paragraphGap != oldValue.paragraphGap || appearance.wheelPaging != oldValue.wheelPaging {
                engine.style(appearance)
            }
            if appearance.idleHideSeconds != oldValue.idleHideSeconds { restartIdleHide() }
            if appearance.automatic != oldValue.automatic || appearance.interval != oldValue.interval {
                resetTimer()
            }
        }
    }
    @Published private(set) var hotKeyError = ""

    private let engine = ReadingEngine()
    private let directory: URL
    private let defaults: UserDefaults
    private let framePrefix: String
    private let container: ModelContainer
    private let context: ModelContext
    private var library: NSWindow!
    private var normal: NSWindow!
    private var contents: NSWindow?
    private var preferences: NSWindow!
    private var status: NSStatusItem?
    private var timer: Timer?
    private var idleHideTask: Task<Void, Never>?
    private var hotKeys: [ReaderAction: (reference: EventHotKeyRef, slot: UInt32)] = [:]
    private var eventHandler: EventHandlerRef?
    private let hotKeyRepeat = HotKeyRepeat()
    private var saveTask: Task<Void, Never>?
    private var hidden = false
    private var session = ReadingSession()
    private var restoringSession = true
    private var startupWindow: ReadingSession.Window?
    private var startupTimeout: Task<Void, Never>?
    private var terminating = false
    private static let sessionKey = "readingSession"

    init(libraryDirectory: URL? = nil, defaults: UserDefaults = .standard) throws {
        self.defaults = defaults
        self.framePrefix = libraryDirectory.map { "Folio-\($0.lastPathComponent)-" } ?? ""
        let files = FileManager.default
        let location = try libraryDirectory ?? files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true)
            .appendingPathComponent("Folio", isDirectory: true)
        directory = location.appendingPathComponent("Books", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = ModelConfiguration(url: location.appendingPathComponent("Library.store"))
        container = try ModelContainer(for: Book.self, configurations: configuration)
        context = container.mainContext
        super.init()
        if let data = defaults.data(forKey: "readerAppearance"),
           let saved = try? JSONDecoder().decode(ReaderAppearance.self, from: data) {
            appearance = saved
        }
        try reload()
        let known = Set(books.map(\.digest))
        let children = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for child in children where child.lastPathComponent.hasPrefix(".import-") ||
            (child.lastPathComponent.count == 64 && !known.contains(child.lastPathComponent)) {
            try? files.removeItem(at: child)
        }
    }

    func start() {
        let standard: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        library = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 490),
                           styleMask: standard, backing: .buffered, defer: false)
        library.title = "Folio 书架"
        library.minSize = NSSize(width: 480, height: 320)
        library.contentView = NSHostingView(rootView: LibraryView(controller: self))
        configure(library, name: "Library")

        normal = ReaderWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 670),
                          styleMask: standard, backing: .buffered, defer: false)
        normal.minSize = NSSize(width: 360, height: 260)
        normal.level = .floating
        normal.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        normal.hidesOnDeactivate = false
        normal.hasShadow = false
        normal.isOpaque = false
        normal.backgroundColor = .clear
        let readerHost = NSHostingView(rootView: ReaderView(controller: self, engine: engine))
        // AppKit owns the outer frame. Changes in the hosted layout must not resize it.
        readerHost.sizingOptions = []
        normal.contentView = readerHost
        configureReaderChrome()
        configure(normal, name: ReadingSession.Window.reader.rawValue)
        connectReader()
        installMenu()
        installHotKeyHandler()
        for action in ReaderAction.allCases {
            applyHotKey(appearance.shortcut(for: action), for: action, starting: true)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        resetTimer()
        restoreSession()
    }

    private func restoreSession() {
        let saved = defaults.data(forKey: Self.sessionKey)
            .flatMap { try? JSONDecoder().decode(ReadingSession.self, from: $0) }
        let book = saved?.bookDigest.flatMap { digest in books.first { $0.digest == digest } } ?? books.first
        session.readerFrame = saved?.readerFrame
        restoreReaderFrame()
        if let book { open(book, reveal: false) }
        hidden = true
        var baseline = saved ?? ReadingSession()
        if saved == nil, selected != nil { baseline.show(.reader) }
        startupWindow = baseline.startupWindow(hasBook: selected != nil,
                                                visibility: appearance.launchVisibility ?? .remember)
        session.visible = Set(startupWindow.map { [$0] } ?? [])
        session.front = startupWindow
        if startupWindow == .reader {
            startupTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                // If WebKit is slow, show the same reader window while it finishes loading. The
                // document-start bootstrap keeps the unfinished page hidden and quiet until styled.
                self?.presentStartup()
            }
        } else {
            presentStartup()
        }
    }

    private func presentStartup(readerFailed: Bool = false) {
        guard restoringSession, !terminating else { return }
        let target: ReadingSession.Window? = readerFailed && startupWindow == .reader ? .library : startupWindow
        if readerFailed { session.hide(.reader) }
        finishStartup()
        switch target {
        case .reader: revealReader()
        case .library:
            // The initial import window must stay visible even if launch activation is deferred.
            library.level = .normal
            library.hidesOnDeactivate = false
            showLibrary()
        case .contents: showContents()
        case .settings: showSettings()
        case nil: saveSession()
        }
    }

    private func finishStartup() {
        startupTimeout?.cancel()
        startupTimeout = nil
        startupWindow = nil
        restoringSession = false
    }

    private func userSelectedWindowDuringStartup() {
        guard restoringSession else { return }
        session.hide(.reader)
        finishStartup()
    }

    func reopen() {
        guard !restoringSession, !terminating else { return }
        if selected == nil {
            showLibrary()
        } else if !normal.isVisible,
                  session.startupWindow(hasBook: true, visibility: appearance.launchVisibility ?? .remember) == .reader {
            revealReader()
        }
    }

    private func saveSession() {
        guard !restoringSession, let encoded = try? JSONEncoder().encode(session) else { return }
        defaults.set(encoded, forKey: Self.sessionKey)
    }

    private func noteShown(_ window: ReadingSession.Window) {
        guard !terminating else { return }
        session.show(window)
        saveSession()
    }

    private func noteHidden(_ window: ReadingSession.Window) {
        guard !terminating else { return }
        session.hide(window)
        saveSession()
    }

    private func windowKind(_ sender: Any?) -> ReadingSession.Window? {
        guard let window = sender as? NSWindow else { return nil }
        guard let identifier = window.identifier?.rawValue else { return nil }
        return ReadingSession.Window(rawValue: identifier)
    }

    private func configureReaderChrome() {
        guard let normal else { return }
        let clean = appearance.clean
        normal.titleVisibility = clean ? .hidden : .visible
        normal.titlebarAppearsTransparent = clean
        if clean {
            normal.styleMask.insert(.fullSizeContentView)
        } else {
            normal.styleMask.remove(.fullSizeContentView)
        }
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            normal.standardWindowButton(button)?.isHidden = clean
        }
        normal.isMovableByWindowBackground = clean
    }

    private func connectReader() {
        engine.onPosition = { [weak self] in self?.savePosition($0) }
        engine.onManualPage = { [weak self] in self?.restartIdleHide() }
        engine.onBoundary = { [weak self] direction in
            guard let self, !self.hidden, self.normal.isVisible else { return }
            self.go(to: self.chapter + direction, anchor: direction < 0 ? "end" : "")
        }
        engine.onLink = { [weak self] path, fragment in
            self?.jump(to: Chapter(title: "", path: path, fragment: fragment))
            self?.restartIdleHide()
        }
        engine.onReady = { [weak self] in self?.presentStartup() }
        engine.onFailure = { [weak self] issue in
            guard let self else { return }
            self.presentStartup(readerFailed: true)
            self.showIssue(issue)
        }
    }

    private func configure(_ window: NSWindow, name: String) {
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(name)
        window.delegate = self
        if window !== normal {
            window.level = .floating
            window.hidesOnDeactivate = true
        }
        window.center()
        window.setFrameUsingName(framePrefix + name)
        // Read the legacy AppKit frame once. The reader records its exact outer frame independently.
        if window !== normal { window.setFrameAutosaveName(framePrefix + name) }
        keepOnScreen(window)
    }

    @objc private func screensChanged() {
        for window in [library, normal, contents, preferences].compactMap({ $0 }) {
            keepOnScreen(window)
        }
    }

    private func keepOnScreen(_ window: NSWindow) {
        if window === normal {
            let frame = fittedReaderFrame(window.frame)
            if frame != window.frame { window.setFrame(frame, display: window.isVisible) }
            return
        }
        guard let bounds = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let frame = window.frame
        if NSScreen.screens.contains(where: { $0.visibleFrame.contains(frame) }) { return }
        let width = min(frame.width, bounds.width)
        let height = min(frame.height, bounds.height)
        let x = min(max(frame.minX, bounds.minX), bounds.maxX - width)
        let y = min(max(frame.minY, bounds.minY), bounds.maxY - height)
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: window.isVisible)
    }

    private func fittedReaderFrame(_ frame: CGRect) -> CGRect {
        ReaderWindowPlacement.visibleFrame(for: frame, displays: NSScreen.screens.map(\.visibleFrame),
                                           fallback: NSScreen.main?.visibleFrame)
    }

    private func restoreReaderFrame() {
        if let frame = session.readerFrame {
            normal.setFrame(fittedReaderFrame(frame), display: false)
        }
    }

    private func captureReaderFrame() {
        guard let normal, !normal.isMiniaturized, !normal.styleMask.contains(.fullScreen),
              session.readerFrame != normal.frame else { return }
        session.readerFrame = normal.frame
        saveSession()
    }

    func windowDidMove(_ notification: Notification) {
        if let normal, notification.object as? NSWindow === normal, normal.isVisible, !restoringSession {
            captureReaderFrame()
        }
    }

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        window !== normal || !ReaderWindow.isDoubleClick(NSApp.currentEvent)
    }

    func windowDidResize(_ notification: Notification) {
        windowDidMove(notification)
    }

    func windowWillClose(_ notification: Notification) {
        guard !terminating, let kind = windowKind(notification.object) else { return }
        noteHidden(kind)
        if kind == .reader {
            captureReaderFrame()
            hotKeyRepeat.stopPaging()
            hidden = true
            restartIdleHide()
            flushProgress()
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if let kind = windowKind(notification.object) {
            if kind == .reader {
                hotKeyRepeat.stopPaging()
                idleHideTask?.cancel()
            }
            noteHidden(kind)
        }
        flushProgress()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if let kind = windowKind(notification.object) {
            noteShown(kind)
            if kind == .reader { restartIdleHide() }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let kind = windowKind(notification.object), kind != .reader {
            noteShown(kind)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let preferences, notification.object as? NSWindow === preferences,
           preferences.firstResponder is RecorderButton {
            preferences.makeFirstResponder(nil)
        }
    }

    private func bringForward(_ window: NSWindow) {
        keepOnScreen(window)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKey()
    }

    @objc func showLibrary() {
        guard let library else { return }
        userSelectedWindowDuringStartup()
        if normal?.isVisible == true {
            library.level = .floating
            library.hidesOnDeactivate = true
        }
        bringForward(library)
        noteShown(.library)
    }

    private func settingsWindow() -> NSWindow {
        if preferences == nil {
            preferences = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 575),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
            preferences.title = "阅读设置"
            let settingsHost = NSHostingView(rootView: PreferencesView(controller: self))
            settingsHost.sizingOptions = []
            preferences.contentView = settingsHost
            configure(preferences, name: "Settings")
        }
        return preferences
    }

    @objc func showSettings() {
        userSelectedWindowDuringStartup()
        bringForward(settingsWindow())
        noteShown(.settings)
    }

    @objc func selectFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .epub]
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] result in
            if result == .OK { self?.importFiles(panel.urls) }
        }
    }

    func importFiles(_ files: [URL]) {
        guard !files.isEmpty, !importing else { return }
        importing = true
        let directory = self.directory
        Task {
            defer { importing = false }
            var errors: [String] = []
            var latest: Book?
            for file in files {
                do {
                    let staged = try await Task.detached(priority: .userInitiated) {
                        try Importer.stage(file, in: directory)
                    }.value
                    latest = try commit(staged)
                } catch {
                    errors.append("\(file.lastPathComponent) · \(error.localizedDescription)")
                }
            }
            if let latest { open(latest) }
            if !errors.isEmpty { showIssue(errors.joined(separator: "\n")) }
        }
    }

    private func commit(_ staged: StagedBook) throws -> Book {
        let files = FileManager.default
        defer { try? files.removeItem(at: staged.directory) }
        if let existing = books.first(where: { $0.digest == staged.digest }) { return existing }
        let metadata = try JSONEncoder().encode(staged.publication)
        let destination = directory.appendingPathComponent(staged.digest)
        try files.moveItem(at: staged.directory, to: destination)
        let book = Book(digest: staged.digest, format: staged.format, metadata: metadata)
        context.insert(book)
        do {
            try context.save()
        } catch {
            context.rollback()
            try? files.removeItem(at: destination)
            throw error
        }
        books.insert(book, at: 0)
        return book
    }

    private func reload() throws {
        books = try context.fetch(FetchDescriptor<Book>(sortBy: [SortDescriptor(\.opened, order: .reverse)]))
    }

    func open(_ book: Book, reveal: Bool = true) {
        let chapters = book.publication.chapters
        guard !chapters.isEmpty else { showIssue("无法读取这本书的章节。"); return }
        flushProgress()
        let changed = selected?.digest != book.digest
        selected = book
        session.bookDigest = book.digest
        chapter = min(max(0, book.chapter), chapters.count - 1)
        if reveal {
            book.opened = .now
            flushProgress()
            try? reload()
        }
        normal.title = book.publication.title
        if changed { loadChapter(anchor: book.anchor) }
        if reveal { revealReader() }
    }

    func go(to index: Int, anchor: String = "") {
        guard let selected, selected.publication.chapters.indices.contains(index) else { return }
        let changed = index != chapter
        chapter = index
        selected.chapter = index
        selected.anchor = anchor
        flushProgress()
        if appearance.continuous {
            engine.restore("c:\(index):" + anchor)
        } else if changed {
            loadChapter(anchor: anchor)
        } else {
            engine.restore(anchor)
        }
    }

    func jump(to item: Chapter) {
        guard let index = selected?.publication.chapters.firstIndex(where: { $0.path == item.path }) else { return }
        go(to: index, anchor: item.fragment.map { "#" + $0 } ?? "")
    }

    private func loadChapter(anchor: String) {
        guard let selected else { return }
        let path = selected.publication.chapters[chapter].path
        engine.open(book: selected, directory: directory.appendingPathComponent(selected.digest),
                    path: path, anchor: appearance.continuous ? "c:\(chapter):" + anchor : anchor,
                    appearance: appearance, entireBook: appearance.continuous)
    }

    private func savePosition(_ anchor: String) {
        guard let selected else { return }
        if appearance.continuous {
            let parts = anchor.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "c", let index = Int(parts[1]),
                  selected.publication.chapters.indices.contains(index) else { return }
            if chapter != index { chapter = index }
            if selected.chapter != index { selected.chapter = index }
            if selected.anchor != parts[2] { selected.anchor = String(parts[2]) }
        } else if selected.anchor != anchor {
            selected.anchor = anchor
        }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            if !Task.isCancelled { self?.flushProgress() }
        }
    }

    private func flushProgress() {
        saveTask?.cancel()
        saveTask = nil
        do { if context.hasChanges { try context.save() } }
        catch { showIssue("无法保存书架或阅读进度。\n\(error.localizedDescription)") }
    }

    private func contentsWindow() -> NSWindow {
        if let contents { return contents }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 440),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "目录"
        window.contentView = NSHostingView(rootView: ContentsView(controller: self))
        configure(window, name: "Contents")
        contents = window
        return window
    }

    @objc func showContents() {
        guard let selected else { showLibrary(); return }
        let publication = selected.publication
        let current = chapter
        let anchor = selected.anchor
        let fragment = anchor.hasPrefix("#") ? String(anchor.dropFirst()) : nil
        let focus = ContentsFocus(row: publication.contentsRow(at: current, fragment: fragment))
        contentsFocus = focus
        userSelectedWindowDuringStartup()
        bringForward(contentsWindow())
        noteShown(.contents)

        guard publication.chapters.indices.contains(current) else { return }
        let path = publication.chapters[current].path
        let related = publication.contents.filter { $0.path == path }
        let candidates = related.compactMap(\.fragment)
        guard related.count > 1, !candidates.isEmpty else { return }
        Task { [weak self] in
            guard let self,
                  let active = await self.engine.visibleContentsFragment(chapter: current, candidates: candidates),
                  self.contentsFocus.request == focus.request, self.contents?.isVisible == true,
                  self.selected?.digest == selected.digest, self.chapter == current else { return }
            self.contentsFocus.row = publication.contentsRow(at: current, fragment: active)
        }
    }

    func selectContents(_ item: Chapter) {
        contents?.orderOut(nil)
        noteHidden(.contents)
        jump(to: item)
        revealReader()
    }

    @objc func previousPage() { page(-1) }
    @objc func nextPage() { page(1) }

    private func page(_ direction: Int, repeating: Bool = false) {
        guard selected != nil, !hidden, normal.isVisible, !normal.isMiniaturized else { return }
        engine.page(direction, coalescing: repeating)
    }

    @objc func toggleReader() {
        guard selected != nil else { showLibrary(); return }
        if !hidden && normal.isVisible && !normal.isMiniaturized {
            hideReader()
        } else {
            revealReader()
        }
    }

    private func revealReader() {
        guard let normal else { return }
        userSelectedWindowDuringStartup()
        hidden = false
        if normal.isMiniaturized { normal.deminiaturize(nil) }
        bringForward(normal)
        captureReaderFrame()
        noteShown(.reader)
        normal.makeFirstResponder(engine.web)
        restartIdleHide()
        resetTimer()
    }

    private func hideReader() {
        captureReaderFrame()
        idleHideTask?.cancel()
        hotKeyRepeat.stopPaging()
        hidden = true
        normal.orderOut(nil)
        noteHidden(.reader)
        flushProgress()
    }

    private func restartIdleHide() {
        idleHideTask?.cancel()
        idleHideTask = nil
        guard let seconds = appearance.idleHideSeconds, seconds > 0,
              let normal, !hidden, normal.isVisible, !normal.isMiniaturized else { return }
        idleHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, !self.hidden, self.normal.isVisible,
                  !self.normal.isMiniaturized else { return }
            self.hideReader()
        }
    }

    private func resetTimer() {
        timer?.invalidate()
        timer = nil
        guard appearance.automatic else { return }
        timer = Timer.scheduledTimer(withTimeInterval: appearance.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.hidden, self.normal.isVisible, !self.normal.isMiniaturized,
                      self.normal.occlusionState.contains(.visible) else { return }
                self.engine.page(1, coalescing: true, manual: false)
            }
        }
    }

    private func showIssue(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Folio"
        alert.informativeText = message
        let window: NSWindow? = library.isVisible ? library : (normal.isVisible ? normal : nil)
        if let window, window.attachedSheet == nil {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let app = NSMenu(title: "Folio")
        appItem.submenu = app
        app.addItem(menuItem("阅读设置…", #selector(showSettings), ","))
        app.addItem(.separator())
        app.addItem(withTitle: "退出 Folio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let file = NSMenu(title: "文件")
        fileItem.submenu = file
        file.addItem(menuItem("导入书籍…", #selector(selectFiles), "o"))
        file.addItem(menuItem("显示书架", #selector(showLibrary), "1"))
        file.addItem(menuItem("显示或隐藏阅读窗", #selector(toggleReader), ""))
        file.addItem(menuItem("目录…", #selector(showContents), "2"))
        file.addItem(menuItem("向前", #selector(previousPage), ""))
        file.addItem(menuItem("向后", #selector(nextPage), ""))
        NSApp.mainMenu = main
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "book.closed", accessibilityDescription: "Folio")
        let menu = NSMenu()
        menu.addItem(menuItem("显示或隐藏阅读窗", #selector(toggleReader), ""))
        menu.addItem(menuItem("显示书架", #selector(showLibrary), ""))
        menu.addItem(menuItem("目录…", #selector(showContents), ""))
        menu.addItem(menuItem("阅读设置…", #selector(showSettings), ""))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Folio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        status = item
    }

    private func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func installHotKeyHandler() {
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, pointer in
            guard let pointer, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x464F4C49, let action = ReaderAction(rawValue: id.id / 2) else {
                return OSStatus(eventNotHandledErr)
            }
            let controller = Unmanaged<LibraryController>.fromOpaque(pointer).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let slot = id.id % 2
            DispatchQueue.main.async {
                controller.handleHotKey(action, slot: slot, pressed: pressed)
            }
            return noErr
        }, events.count, events, pointer, &eventHandler)
    }

    private func handleHotKey(_ action: ReaderAction, slot: UInt32, pressed: Bool) {
        guard hotKeys[action]?.slot == slot else { return }
        if !pressed {
            hotKeyRepeat.release(action)
            return
        }
        guard action == .visibility || (selected != nil && !hidden && normal.isVisible && !normal.isMiniaturized) else { return }
        let delay = Duration.seconds(min(max(NSEvent.keyRepeatDelay, 0.15), 1))
        let interval = Duration.seconds(min(max(NSEvent.keyRepeatInterval, 0.06), 0.25))
        hotKeyRepeat.press(action, delay: delay, interval: interval) { [weak self] repeatPage in
            switch action {
            case .previous: self?.page(-1, repeating: repeatPage)
            case .next: self?.page(1, repeating: repeatPage)
            case .visibility: self?.toggleReader()
            }
        }
    }

    func applyHotKey(_ shortcut: ReaderShortcut, for action: ReaderAction, starting: Bool = false) {
        guard eventHandler != nil else { hotKeyError = "无法启用全局快捷键。"; return }
        if !starting { hotKeyError = "" }
        if hotKeys[action] != nil, shortcut == appearance.shortcut(for: action) { return }
        if ReaderAction.allCases.contains(where: { $0 != action && appearance.shortcut(for: $0) == shortcut }) {
            hotKeyError = "「\(action.title)」的快捷键与另一个阅读操作重复。"
            return
        }
        let old = hotKeys[action]
        let slot: UInt32 = old?.slot == 0 ? 1 : 0
        let id = EventHotKeyID(signature: 0x464F4C49, id: action.rawValue * 2 + slot)
        var candidate: EventHotKeyRef?
        let result = RegisterEventHotKey(UInt32(shortcut.key), UInt32(shortcut.modifiers), id,
                                         GetApplicationEventTarget(), 0, &candidate)
        guard result == noErr, let candidate else {
            hotKeyError = "无法注册「\(action.title)」的快捷键。请尝试其他组合。"
            return
        }
        if let old { UnregisterEventHotKey(old.reference) }
        hotKeyRepeat.release(action)
        hotKeys[action] = (candidate, slot)
        if !starting {
            var updated = appearance
            updated.setShortcut(shortcut, for: action)
            appearance = updated
        }
    }

    func pauseShortcuts() {
        hotKeyRepeat.reset()
        for hotKey in hotKeys.values { UnregisterEventHotKey(hotKey.reference) }
        hotKeys.removeAll()
    }

    func resumeShortcuts() {
        for action in ReaderAction.allCases {
            applyHotKey(appearance.shortcut(for: action), for: action, starting: true)
        }
    }

    func beginTermination() {
        guard !terminating else { return }
        if normal?.isVisible == true { captureReaderFrame() }
        startupTimeout?.cancel()
        restoringSession = false
        saveSession()
        terminating = true
    }

    func shutDown() {
        beginTermination()
        for window in [library, contents, preferences].compactMap({ $0 }) {
            if !window.styleMask.contains(.fullScreen) {
                window.saveFrame(usingName: window.frameAutosaveName)
            }
        }
        timer?.invalidate()
        idleHideTask?.cancel()
        pauseShortcuts()
        if let eventHandler { RemoveEventHandler(eventHandler) }
        if let status { NSStatusBar.system.removeStatusItem(status) }
        flushProgress()
    }
}
