#if !FOLIO_XCODE
import CArchive
#endif
import Foundation

private final class Element {
    let name: String
    let attributes: [String: String]
    var children: [Element] = []
    var parts: [Any] = []

    init(_ name: String, _ attributes: [String: String]) {
        self.name = name.split(separator: ":").last.map(String.init) ?? name
        self.attributes = attributes
    }

    var text: String {
        parts.map { ($0 as? Element)?.text ?? ($0 as? String ?? "") }.joined()
    }

    func first(_ name: String) -> Element? {
        if self.name == name { return self }
        for child in children {
            if let match = child.first(name) { return match }
        }
        return nil
    }
}

private final class XMLTree: NSObject, XMLParserDelegate {
    private var stack: [Element] = []
    private var root: Element?
    private var count = 0

    static func read(_ url: URL) throws -> Element {
        let data = try Data(contentsOf: url)
        guard data.count <= 8 * 1024 * 1024 else { throw ImportError.oversized }
        let probe = String(decoding: data.filter { $0 != 0 }, as: UTF8.self)
        guard !probe.contains("<!ENTITY") else { throw ImportError.damaged }
        let tree = XMLTree()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = tree
        guard parser.parse(), let root = tree.root else { throw ImportError.damaged }
        return root
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        count += 1
        guard stack.count < 96, count <= 100_000 else { parser.abortParsing(); return }
        let element = Element(name, attributes)
        if let parent = stack.last {
            parent.children.append(element)
            parent.parts.append(element)
        } else {
            root = element
        }
        stack.append(element)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.parts.append(string) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }
}

struct EPUB {
    let original: URL
    let directory: URL

    func load(fallbackTitle: String) throws -> Publication {
        let root = directory.appendingPathComponent("epub", isDirectory: true)
        let entries = try unpack(to: root)
        if entries.contains("META-INF/encryption.xml") {
            let encryption = try XMLTree.read(root.appendingPathComponent("META-INF/encryption.xml"))
            func validate(_ element: Element) throws {
                if element.name == "EncryptionMethod",
                   !["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"].contains(element.attributes["Algorithm"] ?? "") {
                    throw ImportError.protected
                }
                for child in element.children { try validate(child) }
            }
            try validate(encryption)
        }
        guard entries.contains("META-INF/container.xml") else { throw ImportError.damaged }
        let container = try XMLTree.read(root.appendingPathComponent("META-INF/container.xml"))
        guard let packagePath = container.first("rootfile")?.attributes["full-path"],
              entries.contains(packagePath) else { throw ImportError.damaged }
        let package = try XMLTree.read(root.appendingPathComponent(packagePath))
        guard let manifest = package.first("manifest"), let spine = package.first("spine") else {
            throw ImportError.damaged
        }
        let title = package.first("metadata")?.first("title")?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var manifestByID: [String: Chapter] = [:]
        var types: [String: String] = [:]
        var navigation: Chapter?
        for item in manifest.children where item.name == "item" {
            guard let id = item.attributes["id"], let href = item.attributes["href"],
                  let type = item.attributes["media-type"],
                  let target = resolve(href, relativeTo: packagePath, entries: entries) else { continue }
            manifestByID[id] = target
            types[target.path] = type
            if item.attributes["properties"]?.split(whereSeparator: \.isWhitespace).contains("nav") == true {
                navigation = target
            }
        }
        var chapters: [Chapter] = []
        for item in spine.children where item.name == "itemref" {
            guard let id = item.attributes["idref"], let target = manifestByID[id],
                  ["application/xhtml+xml", "text/html"].contains(types[target.path]) else {
                throw ImportError.damaged
            }
            chapters.append(Chapter(title: "第 \(chapters.count + 1) 节", path: target.path))
        }
        guard !chapters.isEmpty else { throw ImportError.empty }

        var contents: [Chapter] = []
        let paths = Set(chapters.map(\.path))
        if let navigation,
           let document = try? XMLTree.read(directory.appendingPathComponent(navigation.path)) {
            func findNavigation(_ element: Element) -> Element? {
                if element.name == "nav" && (element.attributes["epub:type"] == "toc" || element.attributes["role"] == "doc-toc") {
                    return element
                }
                for child in element.children {
                    if let result = findNavigation(child) { return result }
                }
                return nil
            }
            func collectLinks(_ element: Element) {
                if element.name == "a", let href = element.attributes["href"],
                   let target = resolve(href, relativeTo: String(navigation.path.dropFirst(5)), entries: entries),
                   paths.contains(target.path) {
                    contents.append(Chapter(title: element.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                            path: target.path, fragment: target.fragment))
                }
                element.children.forEach(collectLinks)
            }
            if let toc = findNavigation(document) ?? document.first("nav") { collectLinks(toc) }
        }
        if contents.isEmpty, let id = spine.attributes["toc"], let ncx = manifestByID[id],
           let toc = try? XMLTree.read(directory.appendingPathComponent(ncx.path)).first("navMap") {
            func collectPoints(_ element: Element) {
                if element.name == "navPoint",
                   let href = element.children.first(where: { $0.name == "content" })?.attributes["src"],
                   let target = resolve(href, relativeTo: String(ncx.path.dropFirst(5)), entries: entries),
                   paths.contains(target.path) {
                    let label = element.children.first(where: { $0.name == "navLabel" })?.text ?? ""
                    contents.append(Chapter(title: label.trimmingCharacters(in: .whitespacesAndNewlines),
                                            path: target.path, fragment: target.fragment))
                }
                element.children.forEach(collectPoints)
            }
            collectPoints(toc)
        }
        var labels: [String: String] = [:]
        for entry in contents where !entry.title.isEmpty {
            if labels[entry.path] == nil { labels[entry.path] = entry.title }
        }
        chapters = chapters.map { Chapter(title: labels[$0.path] ?? $0.title, path: $0.path) }
        return Publication(title: title.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle,
                           chapters: chapters, contents: contents.isEmpty ? chapters : contents, mediaTypes: types)
    }

    private func resolve(_ href: String, relativeTo base: String, entries: Set<String>) -> Chapter? {
        let parts = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let path = first.removingPercentEncoding,
              !path.hasPrefix("/"), !path.contains(":"), !path.contains("\\") else { return nil }
        var components = base.split(separator: "/").dropLast().map(String.init)
        for component in path.split(separator: "/") {
            switch component {
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            case ".": continue
            default: components.append(String(component))
            }
        }
        let resolved = path.isEmpty ? base : components.joined(separator: "/")
        guard entries.contains(resolved) else { return nil }
        return Chapter(title: "", path: "epub/" + resolved,
                       fragment: parts.count == 2 ? parts[1].removingPercentEncoding : nil)
    }

    private func unpack(to root: URL) throws -> Set<String> {
        guard let archive = archive_read_new() else { throw ImportError.damaged }
        defer { archive_read_free(archive) }
        guard archive_read_support_format_zip(archive) == 0,
              archive_read_open_filename(archive, original.path, 64 * 1024) == 0 else { throw ImportError.damaged }
        let files = FileManager.default
        var entries = Set<String>()
        var total = 0
        var count = 0
        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(archive, &entry)
            if status == 1 { break }
            guard status == 0, let entry, let raw = archive_entry_pathname_utf8(entry),
                  let name = String(validatingUTF8: raw) else { throw ImportError.damaged }
            count += 1
            guard count <= 20_000 else { throw ImportError.oversized }
            if archive_entry_is_encrypted(entry) == 1 { throw ImportError.protected }
            let path = name.split(separator: "/", omittingEmptySubsequences: false)
            guard !name.contains("\\"), !path.dropLast().contains(""), !path.contains(".."),
                  !path.contains("."), !name.hasPrefix("/") else { throw ImportError.damaged }
            let type = archive_entry_filetype(entry)
            if type == S_IFDIR { continue }
            guard type == S_IFREG, archive_entry_hardlink(entry) == nil, !name.isEmpty,
                  !name.hasSuffix("/"), entries.insert(name).inserted else { throw ImportError.damaged }
            let maxEntry = 32 * 1024 * 1024
            guard archive_entry_size(entry) <= maxEntry else { throw ImportError.oversized }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let read = buffer.withUnsafeMutableBytes { archive_read_data(archive, $0.baseAddress, $0.count) }
                if read == 0 { break }
                guard read > 0 else { throw ImportError.damaged }
                total += read
                guard total <= 384 * 1024 * 1024, data.count + read <= maxEntry else { throw ImportError.oversized }
                data.append(contentsOf: buffer.prefix(read))
            }
            let destination = root.appendingPathComponent(name)
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // A case-insensitive filesystem can alias two distinct ZIP names.
            guard !files.fileExists(atPath: destination.path) else { throw ImportError.damaged }
            try data.write(to: destination, options: .withoutOverwriting)
        }
        return entries
    }
}
