import Foundation
import CoreFoundation
import CryptoKit
import SwiftData

struct Chapter: Codable, Hashable {
    let title: String
    let path: String
    var fragment: String? = nil
}

struct Publication: Codable {
    let title: String
    let chapters: [Chapter]
    let contents: [Chapter]
    let mediaTypes: [String: String]

    func contentsRow(at chapter: Int, fragment: String? = nil) -> Int? {
        guard chapters.indices.contains(chapter) else { return nil }
        let path = chapters[chapter].path
        let sameChapter = contents.indices.filter { contents[$0].path == path }
        if let fragment, let exact = sameChapter.first(where: { contents[$0].fragment == fragment }) {
            return exact
        }
        if let first = sameChapter.first { return first }

        // Some EPUB tables of contents omit interludes or supplementary chapters.
        let precedingPaths = Set(chapters.prefix(chapter).map(\.path))
        return contents.lastIndex { precedingPaths.contains($0.path) }
    }
}

@Model
final class Book {
    @Attribute(.unique) var digest: String
    var format: String
    var metadata: Data
    var chapter = 0
    var anchor = ""
    var opened = Date()

    init(digest: String, format: String, metadata: Data) {
        self.digest = digest
        self.format = format
        self.metadata = metadata
    }

    var publication: Publication {
        (try? JSONDecoder().decode(Publication.self, from: metadata)) ??
            Publication(title: "存档无法读取", chapters: [], contents: [], mediaTypes: [:])
    }
}

enum ImportError: LocalizedError {
    case unsupported, encoding, damaged, protected, oversized, empty

    var errorDescription: String? {
        switch self {
        case .unsupported: return "请选择 TXT 或 EPUB 文件。"
        case .encoding: return "无法识别 TXT 编码。支持 UTF-8、带 BOM 的 UTF-16 和 GB18030。"
        case .damaged: return "书籍文件损坏或缺少必要的内容。"
        case .protected: return "这本 EPUB 含有 DRM 或应用无法读取的加密资源。"
        case .oversized: return "书籍或解压后的内容超过导入大小限制。"
        case .empty: return "这本书没有可阅读的内容。"
        }
    }
}

struct StagedBook {
    let directory: URL
    let digest: String
    let format: String
    let publication: Publication
}

enum Importer {
    static let maxInputSize = 128 * 1024 * 1024

    static func stage(_ source: URL, in library: URL) throws -> StagedBook {
        let format = source.pathExtension.lowercased()
        guard ["txt", "epub"].contains(format) else { throw ImportError.unsupported }
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true else { throw ImportError.unsupported }
        guard (attributes.fileSize ?? 0) <= maxInputSize else { throw ImportError.oversized }
        let files = FileManager.default
        let directory = library.appendingPathComponent(".import-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let original = directory.appendingPathComponent("original").appendingPathExtension(format)
            try files.copyItem(at: source, to: original)
            let data = try Data(contentsOf: original, options: .mappedIfSafe)
            guard data.count <= maxInputSize else { throw ImportError.oversized }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let title = source.deletingPathExtension().lastPathComponent
            let publication = try format == "txt"
                ? loadText(data, title: title, directory: directory)
                : EPUB(original: original, directory: directory).load(fallbackTitle: title)
            return StagedBook(directory: directory, digest: digest, format: format, publication: publication)
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    static func decode(_ data: Data) -> String? {
        if let value = String(data: data, encoding: .utf8) { return value }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            return String(data: data, encoding: .utf16)
        }
        let encoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: data, encoding: String.Encoding(rawValue: encoding))
    }

    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func loadText(_ data: Data, title: String, directory: URL) throws -> Publication {
        guard let value = decode(data), !value.contains("\0") else { throw ImportError.encoding }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ImportError.empty }
        let heading = try NSRegularExpression(pattern: #"^\s*(第[零〇一二三四五六七八九十百千万兩两0-9]+[章节節卷回部篇]|序章|楔子|尾声|尾聲|番外|chapter\s+\d+)"#, options: .caseInsensitive)
        var chapters: [Chapter] = []
        var paragraphs: [String] = []
        var chapterTitle = title
        var length = 0
        func flush() throws {
            guard !paragraphs.isEmpty else { return }
            let path = "text/\(chapters.count).html"
            let body = paragraphs.map { "<p>\(escape($0))</p>" }.joined(separator: "\n")
            try ("<!doctype html><meta charset=utf-8><body>" + body + "</body>")
                .write(to: directory.appendingPathComponent(path), atomically: true, encoding: .utf8)
            chapters.append(Chapter(title: chapterTitle, path: path))
            paragraphs.removeAll(keepingCapacity: true)
            length = 0
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("text"), withIntermediateDirectories: true)
        var writeError: Error?
        value.enumerateLines { line, stop in
            do {
                if line.count < 100,
                   heading.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    try flush()
                    chapterTitle = line.trimmingCharacters(in: .whitespaces)
                }
                var remainder = line[...]
                repeat {
                    if length >= 32_000 {
                        try flush()
                        chapterTitle = "\(title) · \(chapters.count + 1)"
                    }
                    let piece = remainder.prefix(32_000 - length)
                    paragraphs.append(piece.isEmpty ? " " : String(piece))
                    length += max(1, piece.count)
                    remainder = remainder.dropFirst(piece.count)
                } while !remainder.isEmpty
            } catch {
                writeError = error
                stop = true
            }
        }
        if let writeError { throw writeError }
        try flush()
        return Publication(title: title, chapters: chapters, contents: chapters,
                           mediaTypes: Dictionary(uniqueKeysWithValues: chapters.map { ($0.path, "text/html") }))
    }
}
