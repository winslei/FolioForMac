import AppKit
import Foundation
import SwiftData
import SwiftUI
import XCTest
@testable import Folio

final class ImporterTests: XCTestCase {
    private var root: URL!
    private var library: URL { root.appendingPathComponent("Books") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testEncodings() {
        let text = "简体和繁體"
        XCTAssertEqual(Importer.decode(Data(text.utf8)), text)
        XCTAssertEqual(Importer.decode(text.data(using: .utf16)!), text)
        XCTAssertEqual(Importer.decode(Data([0xBC, 0xF2, 0xCC, 0xE5])), "简体")
    }

    func testTextChaptersStableDigestAndOfflineCopy() throws {
        let input = root.appendingPathComponent("书.txt")
        let copy = root.appendingPathComponent("副本.txt")
        let value = "第一章 开篇\n正文 <script> &\n第二章 下一页\n" + String(repeating: "文", count: 80_001)
        try value.write(to: input, atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(at: input, to: copy)
        let first = try Importer.stage(input, in: library)
        let second = try Importer.stage(copy, in: library)
        try FileManager.default.removeItem(at: input)
        XCTAssertEqual(first.digest, second.digest)
        XCTAssertEqual(first.publication.chapters.count, 4)
        XCTAssertEqual(first.publication.chapters[1].title, "第二章 下一页")
        let html = try String(contentsOf: first.directory.appendingPathComponent("text/0.html"), encoding: .utf8)
        XCTAssertTrue(html.contains("&lt;script&gt; &amp;"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.directory.appendingPathComponent("original.txt").path))
    }

    func testEmptyAndDamagedInputsCleanUp() throws {
        let text = root.appendingPathComponent("empty.txt")
        try Data().write(to: text)
        XCTAssertThrowsError(try Importer.stage(text, in: library)) {
            XCTAssertEqual($0 as? ImportError, .empty)
        }
        let epub = root.appendingPathComponent("bad.epub")
        try Data("not a ZIP".utf8).write(to: epub)
        XCTAssertThrowsError(try Importer.stage(epub, in: library)) {
            XCTAssertEqual($0 as? ImportError, .damaged)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
    }

    func testEPUBSpineNavigationAndResources() throws {
        let epub = try makeEPUB()
        let book = try Importer.stage(epub, in: library)
        XCTAssertEqual(book.publication.title, "湖与山")
        XCTAssertEqual(book.publication.chapters.map(\.title), ["湖边", "山上"])
        XCTAssertEqual(book.publication.contents.first?.fragment, "lake")
        XCTAssertEqual(book.publication.mediaTypes["epub/OPS/图.svg"], "image/svg+xml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: book.directory.appendingPathComponent("epub/OPS/图.svg").path))
    }

    func testContentsLocatesChapterFragmentAndOmittedChapter() {
        let first = Chapter(title: "开篇", path: "first.xhtml")
        let interlude = Chapter(title: "插曲", path: "interlude.xhtml")
        let last = Chapter(title: "终章", path: "last.xhtml")
        let contents = [first, Chapter(title: "小节", path: first.path, fragment: "part-two"), last]
        let book = Publication(title: "目录测试", chapters: [first, interlude, last], contents: contents, mediaTypes: [:])
        XCTAssertEqual(book.contentsRow(at: 0), 0)
        XCTAssertEqual(book.contentsRow(at: 0, fragment: "part-two"), 1)
        XCTAssertEqual(book.contentsRow(at: 1), 1)
        XCTAssertEqual(book.contentsRow(at: 2), 2)
        XCTAssertNil(book.contentsRow(at: 3))
    }

    func testEPUBDRMRejected() throws {
        let epub = try makeEPUB(encrypted: true)
        XCTAssertThrowsError(try Importer.stage(epub, in: library)) {
            XCTAssertEqual($0 as? ImportError, .protected)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
    }

    @MainActor
    func testProgressSurvivesNewModelContainer() throws {
        let store = root.appendingPathComponent("library.store")
        let config = ModelConfiguration(url: store)
        do {
            let container = try ModelContainer(for: Book.self, configurations: config)
            let book = Book(digest: "sample", format: "epub", metadata: Data())
            book.chapter = 3
            book.anchor = "b:7:24"
            container.mainContext.insert(book)
            try container.mainContext.save()
        }
        let reopened = try ModelContainer(for: Book.self, configurations: config)
        let book = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Book>()).first)
        XCTAssertEqual(book.chapter, 3)
        XCTAssertEqual(book.anchor, "b:7:24")
    }

    @MainActor
    func testEPUBRendersInIsolatedReader() async throws {
        _ = NSApplication.shared
        let staged = try Importer.stage(makeEPUB(), in: library)
        let book = Book(digest: staged.digest, format: staged.format,
                        metadata: try JSONEncoder().encode(staged.publication))
        let reader = ReadingEngine()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: WebSurface(web: reader.web))
        hosting.sizingOptions = []
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let frame = window.frame
        defer {
            reader.onPosition = nil
            reader.onFailure = nil
            window.close()
        }
        let rendered = expectation(description: "Styled book generated a reading anchor")
        rendered.assertForOverFulfill = false
        reader.onPosition = { _ in rendered.fulfill() }
        reader.onFailure = { message in XCTFail(message); rendered.fulfill() }
        var appearance = ReaderAppearance()
        appearance.lineSpacing = 0.8
        appearance.paragraphSpacing = 0
        reader.open(book: book, directory: staged.directory, path: staged.publication.chapters[0].path,
                    anchor: "#lake", appearance: appearance)
        await fulfillment(of: [rendered], timeout: 12)
        let page = try await reader.web.evaluateJavaScript("""
            ({ text: document.querySelector("p").textContent,
               shadow: getComputedStyle(document.querySelector("p")).textShadow,
               lineHeight: getComputedStyle(document.querySelector("p")).lineHeight,
               paragraphGap: getComputedStyle(document.querySelector("p")).marginBlockEnd,
               columnWidth: document.body.getBoundingClientRect().width,
               stroke: getComputedStyle(document.querySelector("p")).webkitTextStrokeWidth,
               image: document.querySelector("img").complete && document.querySelector("img").naturalWidth > 0,
               script: !!document.documentElement.getAttribute("data-ran") })
            """) as? [String: Any]
        let fragment = await reader.visibleContentsFragment(chapter: 0, candidates: ["missing", "lake"])
        XCTAssertEqual(fragment, "lake")
        XCTAssertEqual(page?["text"] as? String, "湖边")
        XCTAssertEqual(page?["shadow"] as? String, "none")
        XCTAssertEqual(page?["lineHeight"] as? String, "16px")
        XCTAssertEqual(page?["paragraphGap"] as? String, "0px")
        XCTAssertEqual(page?["stroke"] as? String, "0px")
        XCTAssertEqual(page?["image"] as? Bool, true)
        XCTAssertEqual(page?["script"] as? Bool, false)

        let updated = expectation(description: "Apply the final spacing value after rapid edits")
        updated.assertForOverFulfill = false
        reader.onPosition = { _ in updated.fulfill() }
        for index in 0...30 {
            appearance.lineSpacing = 1 + Double(index) / 30
            reader.style(appearance)
        }
        await fulfillment(of: [updated], timeout: 5)
        let spacing = try await reader.web.evaluateJavaScript("getComputedStyle(document.querySelector('p')).lineHeight")
        XCTAssertEqual(spacing as? String, "40px")

        let resizedText = expectation(description: "The font changes without moving or resizing the window")
        resizedText.assertForOverFulfill = false
        reader.onPosition = { _ in resizedText.fulfill() }
        appearance.size = 12
        reader.style(appearance)
        await fulfillment(of: [resizedText], timeout: 5)
        let changed = try await reader.web.evaluateJavaScript("""
            ({ size: getComputedStyle(document.querySelector("p")).fontSize,
               columnWidth: document.body.getBoundingClientRect().width })
            """) as? [String: Any]
        XCTAssertEqual(changed?["size"] as? String, "12px")
        XCTAssertEqual(changed?["columnWidth"] as? Double, page?["columnWidth"] as? Double)
        XCTAssertEqual(window.frame, frame)
    }

    @MainActor
    func testWholeBookScrollsAcrossChaptersWithoutNavigation() async throws {
        _ = NSApplication.shared
        let input = root.appendingPathComponent("book.txt")
        let text = "第一章\n\n" + String(repeating: "第一章的正文。\n", count: 70) +
                   "第二章\n" + String(repeating: "第二章的正文。\n", count: 70)
        try text.write(to: input, atomically: true, encoding: .utf8)
        let staged = try Importer.stage(input, in: library)
        let book = Book(digest: staged.digest, format: staged.format,
                        metadata: try JSONEncoder().encode(staged.publication))
        let reader = ReadingEngine()
        XCTAssertEqual(reader.web.configuration.preferences.inactiveSchedulingPolicy, .none)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = reader.web
        defer { window.close() }
        let first = expectation(description: "The book starts in the first chapter")
        let initialLayout = expectation(description: "The first layout can complete before displaying the window")
        let second = expectation(description: "Scrolling reaches the second chapter in the same document")
        first.assertForOverFulfill = false
        second.assertForOverFulfill = false
        reader.onPosition = { anchor in
            if anchor.hasPrefix("c:0:") { first.fulfill() }
            if anchor.hasPrefix("c:1:") { second.fulfill() }
        }
        reader.onFailure = { XCTFail($0) }
        reader.onReady = {
            XCTAssertFalse(window.isVisible)
            initialLayout.fulfill()
        }
        reader.open(book: book, directory: staged.directory, path: staged.publication.chapters[0].path,
                    anchor: "c:0:", appearance: ReaderAppearance(), entireBook: true)
        await fulfillment(of: [first, initialLayout], timeout: 12)
        let address = reader.web.url
        let count = try await reader.web.evaluateJavaScript("document.querySelectorAll('[data-folio-chapter]').length")
        XCTAssertEqual(count as? Int, staged.publication.chapters.count)
        let layout = try await reader.web.evaluateJavaScript("""
            ({ hidesScrollbar: getComputedStyle(document.documentElement).scrollbarWidth === "none",
               disablesBounce: getComputedStyle(document.scrollingElement).overscrollBehaviorY === "none",
               hasOverflow: document.scrollingElement.scrollHeight > innerHeight,
               hidesBlank: getComputedStyle(document.querySelector("[data-folio-blank]")).display === "none" })
            """) as? [String: Bool]
        XCTAssertEqual(layout?["hidesScrollbar"], true)
        XCTAssertEqual(layout?["disablesBounce"], true)
        XCTAssertEqual(layout?["hasOverflow"], true)
        XCTAssertEqual(layout?["hidesBlank"], true)
        let selection = try await reader.web.evaluateJavaScript("""
            (() => { let s = getComputedStyle(document.querySelector("p"));
              return { userSelect: s.userSelect, webkitUserSelect: s.webkitUserSelect,
                       property: s.getPropertyValue("-webkit-user-select") }; })()
            """) as? [String: String]
        XCTAssertEqual(selection?["webkitUserSelect"], "none")
        XCTAssertEqual(selection?["property"], "none")
        let bootstrapRemoved = try await reader.web.evaluateJavaScript(
            "document.getElementById('folio-reader-bootstrap') === null")
        XCTAssertEqual(bootstrapRemoved as? Bool, true)
        let marked = try await reader.web.evaluateJavaScript("""
            document.querySelectorAll('[data-folio-chapter]')[1].scrollIntoView(); true
            """)
        XCTAssertEqual(marked as? Bool, true)
        await fulfillment(of: [second], timeout: 5)
        XCTAssertEqual(reader.web.url, address)

        let automaticPage = expectation(description: "Automatic page moves the book")
        automaticPage.assertForOverFulfill = false
        var manualEvents = 0
        reader.onManualPage = { manualEvents += 1 }
        reader.onPosition = { _ in automaticPage.fulfill() }
        reader.page(1, manual: false)
        await fulfillment(of: [automaticPage], timeout: 5)
        XCTAssertEqual(manualEvents, 0)

        let manualPage = expectation(description: "Manual page reports activity")
        reader.onManualPage = { manualPage.fulfill() }
        reader.page(1)
        await fulfillment(of: [manualPage], timeout: 5)
    }

    func testContinuousEPUBKeepsLocalImagesAndLegacyPreferencesDecode() throws {
        let staged = try Importer.stage(makeEPUB(), in: library)
        let base = try XCTUnwrap(URL(string: "folio://test/_folio/whole-book.html"))
        let html = String(decoding: try ContinuousBook.render(staged.publication, root: staged.directory,
                                                               base: base, plain: false), as: UTF8.self)
        XCTAssertTrue(html.contains("folio://test/epub/OPS/%E5%9B%BE.svg"))
        XCTAssertFalse(html.contains("data-ran"))
        let legacy = Data("""
        {"size":20,"font":"system","ink":"#111111","paper":"#FFFFFF","backgroundOpacity":0.4,
         "miniOpacity":0.9,"wheelPaging":false,"automatic":false,"interval":12,"modifiers":2304,"keyCode":7}
        """.utf8)
        let restored = try JSONDecoder().decode(ReaderAppearance.self, from: legacy)
        XCTAssertTrue(restored.continuous)
        XCTAssertTrue(restored.clean)
        XCTAssertEqual(restored.lineHeight, 1.35)
        XCTAssertEqual(restored.paragraphGap, 0.15)
        XCTAssertNil(restored.idleHideSeconds)
        XCTAssertEqual(restored.backgroundOpacity, 0.4)
        XCTAssertEqual(restored.shortcut(for: .visibility), ReaderShortcut(modifiers: 2304, key: 7))
        XCTAssertEqual(restored.shortcut(for: .previous).key, 123)
        XCTAssertEqual(restored.shortcut(for: .next).key, 124)
    }

    @MainActor
    func testShortcutRecorderUsesOneKeyCombination() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                  modifierFlags: [.command, .option], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "x",
                                                  charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        let shortcut = try XCTUnwrap(ReaderShortcut(event: event))
        XCTAssertEqual(shortcut, ReaderShortcut(modifiers: 0x0900, key: 7))
        XCTAssertEqual(shortcut.displayLabel, "⌥⌘X")
    }

    private func makeEPUB(encrypted: Bool = false) throws -> URL {
        let tree = root.appendingPathComponent("fixture")
        var entries = [
            "mimetype": "application/epub+zip",
            "META-INF/container.xml": "<container><rootfiles><rootfile full-path=\"OPS/book.opf\"/></rootfiles></container>",
            "OPS/book.opf": """
            <package xmlns:dc="http://purl.org/dc/elements/1.1/">
            <metadata><dc:title>湖与山</dc:title></metadata>
            <manifest>
              <item id="second" href="second.xhtml" media-type="application/xhtml+xml"/>
              <item id="first" href="first.xhtml" media-type="application/xhtml+xml"/>
              <item id="toc" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
              <item id="image" href="%E5%9B%BE.svg" media-type="image/svg+xml"/>
            </manifest>
            <spine><itemref idref="first"/><itemref idref="second"/></spine>
            </package>
            """,
            "OPS/nav.xhtml": """
            <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>
              <li><a href="first.xhtml#lake">湖边</a></li>
              <li><a href="second.xhtml">山上</a></li>
            </ol></nav></body></html>
            """,
            "OPS/first.xhtml": """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><script>document.documentElement.setAttribute("data-ran", "yes")</script></head><body><p id="lake" style="text-shadow: 1px 1px 2px black; -webkit-text-stroke-width: 1px">湖边</p><img src="%E5%9B%BE.svg"/></body></html>
            """,
            "OPS/second.xhtml": "<html><body>山上</body></html>",
            "OPS/图.svg": "<svg xmlns=\"http://www.w3.org/2000/svg\"/>"
        ]
        if encrypted {
            entries["META-INF/encryption.xml"] = """
            <encryption><EncryptedData><EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/></EncryptedData></encryption>
            """
        }
        for (path, content) in entries {
            let file = tree.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: file, atomically: true, encoding: .utf8)
        }
        let archive = root.appendingPathComponent("fixture.epub")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = tree
        zip.arguments = ["-q", archive.path] + entries.keys.sorted()
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        return archive
    }
}
