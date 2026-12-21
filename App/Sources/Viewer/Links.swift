import Foundation
import UIKit

/// What a tap on text can open. Agents write two kinds of link:
///
///     https://example.com/page          a web page: opens in the browser
///     my-mac:/Users/me/out/plot.png     a file on a machine: opens in the viewer
///
/// The part before the colon is the machine's short host name (`hostname -s`).
/// A path with no machine in front is taken to be on the machine the text came from.
enum TappedLink: Equatable {
    case web(URL)
    case file(host: String?, path: String, line: Int?, sure: Bool)

    /// Reads one word (no spaces in it) as a link, or nil.
    static func parse(_ raw: String) -> TappedLink? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"()[]<>{}*"))
        guard !s.isEmpty, s.count < 2048 else { return nil }
        if s.firstMatch(of: /^https?:\/\//.ignoresCase()) != nil {
            // Closing punctuation belongs to the sentence, and a bracket to whatever wrapped the link.
            var link = s
            while let last = link.last, ".,;:!?".contains(last) || (last == ")" && !link.contains("(")) || (last == "]" && !link.contains("[")) {
                link.removeLast()
            }
            guard let url = URL(string: link) ?? URL(string: link.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? ""),
                  url.host != nil else { return nil }
            return .web(url)
        }
        // machine:/path or machine:~/path
        if let m = s.firstMatch(of: /^([A-Za-z0-9][A-Za-z0-9._\-]{0,62}):((?:\/|~\/)[^\/].*)$/),
           m.1.contains(where: \.isLetter), !["http", "https", "file", "ftp", "ssh", "mailto"].contains(m.1.lowercased()) {
            let rest = String(m.2)
            if let hit = FilePathGuess.parse(rest) { return .file(host: String(m.1), path: hit.path, line: hit.line, sure: true) }
            return nil
        }
        guard let hit = FilePathGuess.parse(s) else { return nil }
        let rooted = hit.path.hasPrefix("/") || hit.path.hasPrefix("~/")
        return .file(host: nil, path: hit.path, line: hit.line, sure: rooted)
    }

    /// A link SwiftUI text can carry: web links as they are, files as
    /// herdr-file://p/<path>?m=<machine>&l=<line>&sure=1.
    var url: URL? {
        switch self {
        case .web(let url): return url
        case .file(let host, let path, let line, let sure):
            guard let q = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
            var c = URLComponents()
            c.scheme = "herdr-file"
            c.host = "p"
            c.percentEncodedPath = "/" + q
            var items: [URLQueryItem] = []
            if let host { items.append(URLQueryItem(name: "m", value: host)) }
            if let line { items.append(URLQueryItem(name: "l", value: String(line))) }
            if sure { items.append(URLQueryItem(name: "sure", value: "1")) }
            if !items.isEmpty { c.queryItems = items }
            return c.url
        }
    }

    /// The other way: a link tapped in SwiftUI text.
    init?(url: URL) {
        if url.scheme == "herdr-file" {
            let path = String(url.path(percentEncoded: false).dropFirst())
            guard !path.isEmpty else { return nil }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
            self = .file(host: item("m"), path: path, line: item("l").flatMap { Int($0) }, sure: item("sure") == "1")
        } else if let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            self = .web(url)
        } else if let hit = FilePathGuess.file(from: url) {
            self = .file(host: nil, path: hit.path, line: hit.line, sure: !hit.guess)
        } else {
            return nil
        }
    }

    /// Words in running text that are links: web addresses, machine:/path, and
    /// rooted paths that name a file (/x/y.png, ~/notes.md).
    static func ranges(in text: String) -> [(Range<String.Index>, TappedLink)] {
        var out: [(Range<String.Index>, TappedLink)] = []
        for m in text.matches(of: /[^\s]+/) {
            let word = String(text[m.range])
            guard word.contains("/") else { continue }
            // Leave wrapping brackets and closing punctuation outside the link.
            var a = m.range.lowerBound, b = m.range.upperBound
            while a < b, "`'\"([<{*".contains(text[a]) { a = text.index(after: a) }
            while a < b, "`'\")]>}*.,;:!?".contains(text[text.index(before: b)]) { b = text.index(before: b) }
            guard a < b, let link = parse(String(text[a..<b])) else { continue }
            if case .file(_, _, _, let sure) = link, !sure { continue }
            out.append((a..<b, link))
        }
        return out
    }

    /// Marks the links in attributed text that has none there yet.
    static func linkify(_ input: AttributedString) -> AttributedString {
        var a = input
        let text = String(a.characters)
        guard text.contains("/") else { return a }
        for (range, link) in ranges(in: text) {
            guard let url = link.url,
                  let lower = AttributedString.Index(range.lowerBound, within: a),
                  let upper = AttributedString.Index(range.upperBound, within: a) else { continue }
            if a[lower..<upper].runs.contains(where: { $0.link != nil }) { continue }
            a[lower..<upper].link = url
        }
        return a
    }
}

extension FileViewer {
    /// Opens a tapped link: a web page in the browser, a file in the viewer,
    /// fetched from the machine the link names (or `store`'s when it names none).
    func open(_ link: TappedLink, cwd: String?, from store: AppStore) {
        switch link {
        case .web(let url):
            UIApplication.shared.open(url)
        case .file(let host, let path, let line, let sure):
            guard let host else {
                open(path: path, cwd: cwd, line: line, on: store, quiet: !sure)
                return
            }
            Task {
                let target = await machine(named: host, near: store)
                // Another machine has its own folders: a relative start means nothing there.
                open(path: path, cwd: target === store ? cwd : nil, line: line, on: target, quiet: false)
            }
        }
    }
}
