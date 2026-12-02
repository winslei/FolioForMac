import AppKit
import SwiftUI
import WebKit

struct ReaderAppearance: Codable, Equatable {
    var size = 20.0
    var lineSpacing: Double? = nil
    var paragraphSpacing: Double? = nil
    var lineHeight: Double { lineSpacing ?? 1.35 }
    var paragraphGap: Double { paragraphSpacing ?? 0.15 }
    var font = "system"
    var ink = "#E8DBC4"
    var paper = "#211E1A"
    var backgroundOpacity = 1.0
    var continuousScroll: Bool? = nil
    var cleanWindow: Bool? = nil
    var launchVisibility: ReaderLaunchVisibility? = nil
    var continuous: Bool { continuousScroll ?? true }
    var clean: Bool { cleanWindow ?? true }
    var previousShortcut: ReaderShortcut? = nil
    var nextShortcut: ReaderShortcut? = nil
    var wheelPaging = false
    var automatic = false
    var interval = 12.0
    var idleHideSeconds: Int? = nil
    var modifiers = 0x0900
    var keyCode = 7
}

struct ReaderShortcut: Codable, Equatable {
    var modifiers: Int
    var key: Int
}

enum ReaderAction: UInt32, CaseIterable, Identifiable {
    case previous = 1, next, visibility
    var id: UInt32 { rawValue }
    var title: String {
        switch self {
        case .previous: return "向前"
        case .next: return "向后"
        case .visibility: return "显示／隐藏"
        }
    }
}

extension ReaderAppearance {
    func shortcut(for action: ReaderAction) -> ReaderShortcut {
        switch action {
        case .previous: return previousShortcut ?? ReaderShortcut(modifiers: 0x0900, key: 123)
        case .next: return nextShortcut ?? ReaderShortcut(modifiers: 0x0900, key: 124)
        case .visibility: return ReaderShortcut(modifiers: modifiers, key: keyCode)
        }
    }

    mutating func setShortcut(_ shortcut: ReaderShortcut, for action: ReaderAction) {
        switch action {
        case .previous: previousShortcut = shortcut
        case .next: nextShortcut = shortcut
        case .visibility: modifiers = shortcut.modifiers; keyCode = shortcut.key
        }
    }
}

private final class BookResources: NSObject, WKURLSchemeHandler {
    var root: URL?
    var identifier = ""
    var mediaTypes: [String: String] = [:]
    var continuousData: Data?

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let root, let url = task.request.url, url.host == identifier,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let path = String(components.percentEncodedPath.dropFirst()).removingPercentEncoding ?? ""
        let mime = path == ContinuousBook.path ? "text/html" : mediaTypes[path]
        guard let mime, !path.split(separator: "/").contains("..") else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let data = path == ContinuousBook.path ? continuousData :
            (try? Data(contentsOf: root.appendingPathComponent(path), options: .mappedIfSafe))
        guard let data else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let policy = "default-src 'none'; img-src folio: data:; style-src folio: 'unsafe-inline'; font-src folio: data:; media-src folio:; base-uri 'none'; form-action 'none'"
        if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                          headerFields: ["Content-Type": mime, "Content-Security-Policy": policy]) {
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        } else {
            task.didFailWithError(URLError(.cannotParseResponse))
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

private final class ReaderMessages: NSObject, WKScriptMessageHandler {
    weak var target: ReadingEngine?

    @MainActor
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

@MainActor
final class ReadingEngine: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let web: WKWebView
    private let resources = BookResources()
    private let world = WKContentWorld.world(name: "FolioReader")
    private var pendingAnchor = ""
    private var navigation: WKNavigation?
    private var activePath = ""
    private var ready = false
    private var rulesReady = false
    private var request: URLRequest?
    private var currentAppearance = ReaderAppearance()
    private var isPlain = false
    private var loadTask: Task<Void, Never>?
    private var styleTask: Task<Void, Never>?
    private var pendingPageCalls = 0
    private var continuousDigest: String?
    var onPosition: ((String) -> Void)?
    var onManualPage: (() -> Void)?
    var onBoundary: ((Int) -> Void)?
    var onLink: ((String, String?) -> Void)?
    var onFailure: ((String) -> Void)?
    var onReady: (() -> Void)?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // Dragging the floating reader makes WebKit briefly mark it occluded. Keep the page
        // running at full speed so the first scroll after the drag doesn't wait on a resume.
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.setURLSchemeHandler(resources, forURLScheme: "folio")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.bootstrapStyle, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        web.underPageBackgroundColor = .clear
        web.setValue(false, forKey: "drawsBackground")
        // A floating, transparent window is treated as occluded while it is being moved.
        // WebKit then throttles rendering, which makes the first scrolls after the drag stall.
        Self.disableOcclusionDetection(on: web)
        web.navigationDelegate = self
        let messages = ReaderMessages()
        messages.target = self
        configuration.userContentController.add(messages, contentWorld: world, name: "reader")
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "FolioOfflineV1",
            encodedContentRuleList: """
            [
              {"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}}
            ]
            """
        ) { [weak self] rules, _ in
            Task { @MainActor in
                guard let self else { return }
                guard let rules else {
                    self.onFailure?("无法启用 EPUB 的离线资源限制。")
                    return
                }
                self.web.configuration.userContentController.add(rules)
                self.rulesReady = true
                self.startRequest()
            }
        }
    }

    func open(book: Book, directory: URL, path: String, anchor: String, appearance: ReaderAppearance, entireBook: Bool = false) {
        loadTask?.cancel()
        styleTask?.cancel()
        pendingPageCalls = 0
        request = nil
        navigation = nil
        web.stopLoading()
        resources.root = directory
        resources.identifier = "book-" + book.digest.prefix(32)
        resources.mediaTypes = book.publication.mediaTypes
        isPlain = book.format == "txt"
        activePath = entireBook ? ContinuousBook.path : path
        ready = false
        pendingAnchor = anchor
        currentAppearance = appearance
        var url = URLComponents()
        url.scheme = "folio"
        url.host = resources.identifier
        url.path = "/" + activePath
        guard let address = url.url else { return }
        if entireBook, continuousDigest != book.digest {
            resources.continuousData = nil
            let publication = book.publication
            let digest = book.digest
            let plain = isPlain
            loadTask = Task { [weak self] in
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try ContinuousBook.render(publication, root: directory, base: address, plain: plain)
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    self.continuousDigest = digest
                    self.resources.continuousData = data
                    self.request = URLRequest(url: address)
                    self.startRequest()
                } catch {
                    if !Task.isCancelled { self?.onFailure?("无法生成连续阅读页面。") }
                }
            }
        } else {
            request = URLRequest(url: address)
            startRequest()
        }
    }

    private func startRequest() {
        guard rulesReady, let request else { return }
        self.request = nil
        navigation = web.load(request)
    }

    func style(_ appearance: ReaderAppearance) {
        currentAppearance = appearance
        styleTask?.cancel()
        guard ready else { return }
        styleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !Task.isCancelled, self.ready else { return }
            self.runStyle(restore: nil)
        }
    }

    func page(_ direction: Int, coalescing: Bool = false, manual: Bool = true) {
        guard ready, let navigation, !coalescing || pendingPageCalls == 0 else { return }
        pendingPageCalls += 1
        web.callAsyncJavaScript("readerPage(direction, manual); return true",
                                arguments: ["direction": direction, "manual": manual],
                                in: nil, in: world) { [weak self] _ in
            guard let self, navigation === self.navigation else { return }
            self.pendingPageCalls -= 1
        }
    }

    func visibleContentsFragment(chapter: Int, candidates: [String]) async -> String? {
        guard ready, let navigation else { return nil }
        let result = try? await web.callAsyncJavaScript(
            "return readerContentsFragment(chapter, candidates)",
            arguments: ["chapter": chapter, "candidates": candidates], in: nil, contentWorld: world
        )
        guard navigation === self.navigation else { return nil }
        return result as? String
    }

    func restore(_ anchor: String) {
        if ready {
            web.callAsyncJavaScript("readerRestore(anchor); readerReport()", arguments: ["anchor": anchor],
                                    in: nil, in: world, completionHandler: nil)
        } else {
            pendingAnchor = anchor
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === self.navigation else { return }
        webView.evaluateJavaScript(Self.engine, in: nil, in: world) { [weak self] result in
            guard let self, navigation === self.navigation else { return }
            if case .failure = result {
                self.onFailure?("无法初始化阅读页面。")
                return
            }
            self.ready = true
            self.runStyle(restore: self.pendingAnchor, initialNavigation: navigation)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation { onFailure?("无法打开阅读页面。") }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation { onFailure?("无法载入书籍内容。") }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, url.scheme == "folio", url.host == resources.identifier,
              action.targetFrame?.isMainFrame == true else { decisionHandler(.cancel); return }
        let path = String(url.path.dropFirst())
        if action.navigationType == .linkActivated {
            decisionHandler(.cancel)
            onLink?(path, url.fragment?.removingPercentEncoding)
        } else {
            decisionHandler(path == activePath ? .allow : .cancel)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard ready, message.frameInfo.isMainFrame,
              let event = message.body as? [String: Any],
              let href = event["url"] as? String, let url = URL(string: href),
              url.host == resources.identifier, String(url.path.dropFirst()) == activePath else { return }
        if let position = event["position"] as? String { onPosition?(position) }
        if event["manualPage"] as? Bool == true { onManualPage?() }
        if let boundary = event["boundary"] as? Int { onBoundary?(boundary) }
    }

    private func runStyle(restore: String?, initialNavigation: WKNavigation? = nil) {
        let settings = currentAppearance
        let args: [String: Any] = [
            "size": settings.size, "font": settings.font, "ink": settings.ink, "lineHeight": settings.lineHeight,
            "paragraphGap": settings.paragraphGap, "anchor": restore as Any? ?? NSNull(), "wheel": settings.wheelPaging && activePath != ContinuousBook.path,
            "plain": isPlain, "continuous": activePath == ContinuousBook.path
        ]
        web.callAsyncJavaScript(
            "readerStyle(size, font, ink, lineHeight, paragraphGap, anchor, wheel, plain, continuous); return true",
            arguments: args, in: nil, in: world
        ) { [weak self] result in
            guard let self, let initialNavigation, initialNavigation === self.navigation else { return }
            switch result {
            case .success: self.onReady?()
            case .failure: self.onFailure?("无法初始化阅读页面。")
            }
        }
    }

    /// The reader window floats over other apps and is transparent, so WindowServer may report it
    /// as occluded while it is dragged even though it stays visible. Turn that heuristic off so a
    /// temporary occlusion can't throttle the page just as the next page turn is requested.
    private static func disableOcclusionDetection(on web: WKWebView) {
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: selector), to: Setter.self)(web, selector, false)
    }

    /// Runs before the book document is parsed. The reader window can be ordered on screen by the
    /// startup fallback before `readerStyle` finishes; keep that first paint transparent and still.
    private static let bootstrapStyle = #"""
    (function () {
        var style = document.createElement("style");
        style.id = "folio-reader-bootstrap";
        style.textContent = `html, body { background: transparent !important; scrollbar-width: none !important; }
            html { opacity: 0 !important; }
            ::-webkit-scrollbar { display: none !important; width: 0 !important; height: 0 !important; }`;
        (document.head || document.documentElement).appendChild(style);
    })();
    """#

    private static let engine = #"""
    var readerWheel = false, readerWheelTime = 0, readerTimer;
    var readerBlocks = [];
    function readerSend(event) {
        window.webkit.messageHandlers.reader.postMessage({url: location.href, ...event});
    }
    function readerTextNodes(element) {
        const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
        const nodes = [];
        while (walker.nextNode()) nodes.push(walker.currentNode);
        return nodes;
    }
    var readerSections = [];
    const readerSelector = "p, li, h1, h2, h3, h4, h5, h6, pre, blockquote, img, div, section";
    function readerBlocksFor(container) {
        const candidates = [...container.querySelectorAll(readerSelector)];
        const leaves = candidates.filter(el => !el.querySelector(readerSelector));
        return leaves.length ? leaves : [container];
    }
    function readerSectionAtTop() {
        let left = 0, right = readerSections.length - 1;
        while (left < right) {
            const middle = Math.floor((left + right) / 2);
            if (readerSections[middle].getBoundingClientRect().bottom <= 4) left = middle + 1;
            else right = middle;
        }
        return left;
    }
    function readerAnchor() {
        const chapter = readerSectionAtTop();
        const prefix = readerSections.length ? `c:${chapter}:` : "";
        const root = document.scrollingElement;
        if (root.scrollTop < 1) return prefix + "0";
        const blocks = readerSections.length ? readerBlocks[chapter] : readerBlocks;
        for (const [index, block] of blocks.entries()) {
            const bounds = block.getBoundingClientRect();
            if (bounds.bottom <= 4 || bounds.height <= 0) continue;
            const x = Math.max(1, Math.min(bounds.left + 2, innerWidth - 2));
            const y = Math.max(4, bounds.top + 2);
            const caret = document.caretRangeFromPoint(x, y);
            if (caret && block.contains(caret.startContainer) && caret.startContainer.nodeType === 3) {
                let offset = 0;
                for (const node of readerTextNodes(block)) {
                    if (node === caret.startContainer) return prefix + `b:${index}:${offset + caret.startOffset}`;
                    offset += node.length;
                }
            }
            return prefix + `b:${index}:0`;
        }
        return prefix + "0";
    }
    function readerContentsFragment(chapter, candidates) {
        if (readerSections.length && chapter !== readerSectionAtTop()) return null;
        const section = readerSections[chapter] || document;
        let closest = null, closestTop = -Infinity;
        for (const id of candidates) {
            const escaped = CSS.escape(id);
            const target = section.querySelector(`#${escaped}, [name="${escaped}"]`);
            if (!target || !target.getClientRects().length) continue;
            const top = target.getBoundingClientRect().top;
            if (top <= 24 && top >= closestTop) {
                closest = id;
                closestTop = top;
            }
        }
        return closest;
    }
    function readerRestore(anchor) {
        const match = /^c:(\d+):(.*)$/.exec(anchor);
        const chapter = match ? Number(match[1]) : 0;
        const section = readerSections[chapter];
        const blocks = section ? readerBlocks[chapter] : readerBlocks;
        if (match) anchor = match[2];
        if (anchor === "end") {
            if (section) section.scrollIntoView({block: "end"});
            else scrollTo(0, document.scrollingElement.scrollHeight);
        } else if (anchor.startsWith("#")) {
            const id = anchor.slice(1);
            const target = section
                ? section.querySelector(`#${CSS.escape(id)}, [name="${CSS.escape(id)}"]`)
                : document.getElementById(id) || document.getElementsByName(id)[0];
            (target || section)?.scrollIntoView();
        } else if (anchor.startsWith("b:")) {
            const [, index, character] = anchor.split(":");
            const block = blocks[Number(index)];
            if (!block) { section?.scrollIntoView(); return; }
            let offset = Number(character);
            if (offset > 0) {
                for (const node of readerTextNodes(block)) {
                    if (offset <= node.length) {
                        const range = document.createRange();
                        range.setStart(node, Math.min(offset, Math.max(0, node.length - 1)));
                        range.setEnd(node, Math.min(node.length, offset + 1));
                        scrollBy(0, range.getBoundingClientRect().top - 3);
                        return;
                    }
                    offset -= node.length;
                }
            }
            block.scrollIntoView();
        } else if (section && chapter > 0) {
            section.scrollIntoView();
        } else {
            scrollTo(0, 0);
        }
    }
    function readerReport() { readerSend({position: readerAnchor()}); }
    var lastManualPage = -Infinity;
    function readerManualPage() {
        const now = performance.now();
        if (now - lastManualPage < 250) return;
        lastManualPage = now;
        readerSend({manualPage: true});
    }
    function readerCanScroll(direction) {
        const root = document.scrollingElement;
        return direction < 0 ? root.scrollTop > 1 :
               root.scrollTop < root.scrollHeight - root.clientHeight - 1;
    }
    function readerPage(direction, manual = true) {
        const root = document.scrollingElement;
        const top = root.scrollTop;
        const bottom = Math.max(0, root.scrollHeight - root.clientHeight);
        if ((direction < 0 && top <= 1) || (direction > 0 && top >= bottom - 1)) {
            if (!readerSections.length) {
                if (manual) readerManualPage();
                readerSend({boundary: direction});
            }
            return;
        }
        if (manual) readerManualPage();
        scrollBy(0, direction * Math.max(32, innerHeight - 38));
        readerReport();
    }
    function readerStyle(size, font, ink, lineHeight, paragraphGap, anchor, wheel, plain, continuous) {
        const position = anchor ?? readerAnchor();
        readerWheel = wheel;
        let style = document.getElementById("folio-reader-style");
        if (!style) {
            style = document.createElementNS("http://www.w3.org/1999/xhtml", "style");
            style.id = "folio-reader-style";
            (document.head || document.documentElement).appendChild(style);
        }
        const family = {system: "-apple-system, sans-serif", serif: '"Songti SC", serif',
                        mono: '"Menlo", monospace'}[font] || "-apple-system, sans-serif";
        style.textContent = `html,body { background: transparent !important; scroll-behavior: auto !important; }
          html { font-size: ${size}px !important; }
          html, body { scrollbar-width: none !important; overscroll-behavior: none !important; }
          ::-webkit-scrollbar { display: none !important; width: 0 !important; height: 0 !important; }
          body { margin: 0 auto !important; padding: 12px clamp(12px, 4vw, 42px) 24px !important;
                 box-sizing: border-box; max-width: 920px; }
          body, p, p *, li, li *, blockquote { line-height: ${lineHeight} !important; }
          p { margin-block: 0 ${paragraphGap}em !important; }
          body, body * { color: ${ink} !important; text-shadow: none !important;
                         -webkit-text-stroke-width: 0 !important;
                         -webkit-user-select: none !important; user-select: none !important; }
          body, p, li, blockquote { font-family: ${family} !important; }
          body, p, li, blockquote { font-size: ${size}px !important; }
          img, svg, video { max-width: 100% !important; }
          img { height: auto; }
          section[data-folio-chapter] { display: flow-root; }
          ${plain ? "p { white-space: pre-wrap; overflow-wrap: anywhere; } p[data-folio-blank] { display: none !important; }" : ""}`;
        if (!readerBlocks.length && document.body) {
            if (plain) {
                for (const paragraph of document.querySelectorAll("p")) {
                    if (!paragraph.textContent.trim()) paragraph.setAttribute("data-folio-blank", "");
                }
            }
            readerSections = continuous ? [...document.querySelectorAll("body > section[data-folio-chapter]")] : [];
            readerBlocks = readerSections.length ? readerSections.map(readerBlocksFor) : readerBlocksFor(document.body);
        }
        readerRestore(position);
        document.getElementById("folio-reader-bootstrap")?.remove();
        readerReport();
    }
    addEventListener("scroll", () => {
        clearTimeout(readerTimer);
        readerTimer = setTimeout(readerReport, 90);
    }, {passive: true});
    addEventListener("wheel", event => {
        if (!event.deltaY || event.ctrlKey) return;
        if (!readerWheel) {
            if (readerCanScroll(Math.sign(event.deltaY))) readerManualPage();
            return;
        }
        event.preventDefault();
        if (performance.now() - readerWheelTime > 300) {
            readerWheelTime = performance.now();
            readerPage(Math.sign(event.deltaY));
        }
    }, {passive: false});
    addEventListener("keydown", event => {
        const previous = ["ArrowLeft", "PageUp"].includes(event.key) || (event.key === " " && event.shiftKey);
        const next = ["ArrowRight", "PageDown"].includes(event.key) || (event.key === " " && !event.shiftKey);
        if ((previous || next) && !event.metaKey && !event.ctrlKey && !event.altKey) {
            event.preventDefault();
            readerPage(previous ? -1 : 1);
        } else if (!event.metaKey && !event.ctrlKey && !event.altKey) {
            if (["ArrowUp", "Home"].includes(event.key) && readerCanScroll(-1)) readerManualPage();
            if (["ArrowDown", "End"].includes(event.key) && readerCanScroll(1)) readerManualPage();
        }
    });
    """#
}

struct WebSurface: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
