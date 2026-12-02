import Foundation

/// Combines reflowable chapters into one document, keeping chapter-relative links and images.
enum ContinuousBook {
    static let path = "_folio/whole-book.html"
    private static let body = try! NSRegularExpression(pattern: #"(?is)<body\b[^>]*>(.*)</body\s*>"#)
    private static let headers = try! NSRegularExpression(pattern: #"(?is)<(script|style|iframe|object)\b[^>]*>.*?</\1\s*>|<(link|base|meta|embed)\b[^>]*>"#)
    private static let links = try! NSRegularExpression(pattern: #"(?i)(?<=\s)(src|href|xlink:href|poster)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)

    static func render(_ publication: Publication, root: URL, base: URL, plain: Bool) throws -> Data {
        var html = Data("<!doctype html><html><head><meta charset=utf-8></head><body>".utf8)
        for (index, chapter) in publication.chapters.enumerated() {
            let data = try Data(contentsOf: root.appendingPathComponent(chapter.path), options: .mappedIfSafe)
            guard let document = Importer.decode(data) else { throw ImportError.encoding }
            let range = NSRange(document.startIndex..., in: document)
            let content = body.firstMatch(in: document, range: range)
                .flatMap { Range($0.range(at: 1), in: document) }
                .map { String(document[$0]) } ?? document
            let cleaned = plain ? content : rebase(content, chapter: chapter.path, base: base)
            html.append(contentsOf: "<section data-folio-chapter=\(index)>\(cleaned)</section>".utf8)
        }
        html.append(contentsOf: "</body></html>".utf8)
        return html
    }

    private static func rebase(_ content: String, chapter: String, base: URL) -> String {
        let cleaned = headers.stringByReplacingMatches(in: content, range: NSRange(content.startIndex..., in: content), withTemplate: "")
        var address = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        address.path = "/" + chapter
        let text = NSMutableString(string: cleaned)
        let source = cleaned as NSString
        for match in links.matches(in: cleaned, range: NSRange(location: 0, length: source.length)).reversed() {
            let attribute = source.substring(with: match.range(at: 1))
            guard let range = (2...4).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
            let raw = source.substring(with: range).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: raw, relativeTo: address.url)?.absoluteURL,
                  url.scheme == "folio", url.host == base.host else { continue }
            text.replaceCharacters(in: match.range, with: "\(attribute)=\"\(Importer.escape(url.absoluteString))\"")
        }
        return text as String
    }
}
