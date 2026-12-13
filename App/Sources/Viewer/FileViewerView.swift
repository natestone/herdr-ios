import SwiftUI
import UIKit
import PDFKit
import QuickLook
import WebKit

/// The viewer's screen: a header (close, name, share, full screen) over the
/// file, shown with whatever fits its type.
struct FileViewerView: View {
    /// Side panel on iPad (true) or full screen (false).
    var panel = false
    @State private var viewer = FileViewer.shared
    @State private var showSource = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(HC.border).frame(height: HM.hairline)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(HC.background)
        // Links inside a Markdown file lead to other files on the same machine.
        .environment(\.openURL, OpenURLAction { url in
            guard let hit = FilePathGuess.file(from: url) else { return .systemAction }
            viewer.openLinked(path: hit.path, line: hit.line, quiet: hit.guess)
            return .handled
        })
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            icon("xmark", label: "Close") { viewer.close() }
            VStack(alignment: .leading, spacing: 1) {
                Text(viewer.item?.name ?? "").font(HF.ui(15.5, .semibold)).foregroundStyle(HC.fg).lineLimit(1).truncationMode(.middle)
                if let item = viewer.item {
                    Text(verbatim: "\(item.machine) · \(item.remote ?? item.path)")
                        .font(HF.ui(11.5)).foregroundStyle(HC.dim).lineLimit(1).truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
            if case .ready(let url) = viewer.item?.state {
                if Kind.of(url).hasSource {
                    icon(showSource ? "doc.richtext" : "chevron.left.forwardslash.chevron.right",
                         label: showSource ? "Show formatted" : "Show source") { showSource.toggle() }
                }
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40)
                }
                .foregroundStyle(HC.fg)
                .accessibilityLabel("Share")
            }
            Menu {
                Button("Reload", systemImage: "arrow.clockwise") { viewer.reload() }
                if !viewer.history.isEmpty {
                    Section("Earlier") {
                        ForEach(viewer.history) { h in
                            Button(h.name) { viewer.show(h) }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40)
            }
            .foregroundStyle(HC.fg)
            .accessibilityLabel("More")
            if panel || viewer.expanded {
                icon(viewer.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                     label: viewer.expanded ? "Back to side panel" : "Full screen") {
                    withAnimation(.smooth(duration: 0.25)) { viewer.expanded.toggle() }
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 52)
    }

    private func icon(_ symbol: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).frame(width: 40, height: 40).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(HC.fg)
        .accessibilityLabel(label)
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch viewer.item?.state {
        case .ready(let url):
            FileContent(url: url, line: viewer.item?.line, source: showSource).id(url)
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't show this file", systemImage: "doc.questionmark")
            } description: {
                Text(message)
            } actions: {
                Button("Try again") { viewer.reload() }.buttonStyle(.glass)
            }
        case .loading(let fraction):
            VStack(spacing: 12) {
                if let fraction { ProgressView(value: fraction).frame(width: 180) } else { ProgressView() }
                Text(fraction == nil ? "Fetching…" : "Fetching \(Int(fraction! * 100))%").font(HF.ui(13.5)).foregroundStyle(HC.muted)
            }
        case nil:
            Color.clear
        }
    }
}

/// How a downloaded file is shown.
private enum Kind {
    case markdown, text, image, pdf, web, quickLook

    var hasSource: Bool { self == .markdown }

    static func of(_ url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "md", "markdown", "mdx": return .markdown
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff": return .image
        case "pdf": return .pdf
        case "html", "htm", "svg": return .web
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf", "csv",
             "mp4", "mov", "m4v", "mp3", "wav", "m4a", "zip", "usdz": return .quickLook
        default:
            // Anything that reads as text is shown as text; the rest goes to Quick Look.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= 4 * 1024 * 1024, let data = try? Data(contentsOf: url), String(data: data, encoding: .utf8) != nil,
                  !data.prefix(4096).contains(0) else { return .quickLook }
            return .text
        }
    }
}

private struct FileContent: View {
    let url: URL
    var line: Int?
    var source: Bool

    var body: some View {
        switch Kind.of(url) {
        case .markdown:
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if source {
                PlainText(text: text, line: line)
            } else {
                ScrollView {
                    ChatMarkdown(text: text)
                        .frame(maxWidth: 760, alignment: .leading)
                        .padding(18)
                        .frame(maxWidth: .infinity)
                        .textSelection(.enabled)
                }
            }
        case .text:
            PlainText(text: (try? String(contentsOf: url, encoding: .utf8)) ?? "", line: line)
        case .image:
            if let image = UIImage(contentsOfFile: url.path) { ZoomableImage(image: image) } else { QuickLook(url: url) }
        case .pdf:
            PDFPage(url: url)
        case .web:
            WebPage(url: url)
        case .quickLook:
            QuickLook(url: url)
        }
    }
}

// MARK: Text

/// Monospaced, selectable, and it can open on a line (`file.py:42`).
private struct PlainText: UIViewRepresentable {
    let text: String
    var line: Int?

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.isEditable = false
        v.backgroundColor = .clear
        v.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 24, right: 12)
        v.alwaysBounceVertical = true
        v.dataDetectorTypes = []
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        let size = max(11, UserDefaults.standard.double(forKey: "terminalFontSize").rounded() == 0 ? 13 : UserDefaults.standard.double(forKey: "terminalFontSize"))
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let a = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label])
        var focus: NSRange?
        if let line, line > 0 {
            let ns = text as NSString
            var start = 0, n = 1
            while n < line, start < ns.length {
                let r = ns.lineRange(for: NSRange(location: start, length: 0))
                start = NSMaxRange(r); n += 1
            }
            if n == line, start < ns.length {
                let r = ns.lineRange(for: NSRange(location: start, length: 0))
                a.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.28), range: r)
                focus = r
            }
        }
        guard context.coordinator.shown != text || context.coordinator.line != line else { return }
        context.coordinator.shown = text
        context.coordinator.line = line
        v.attributedText = a
        if let focus {
            DispatchQueue.main.async {
                v.layoutManager.ensureLayout(for: v.textContainer)
                var rect = v.layoutManager.boundingRect(forGlyphRange: v.layoutManager.glyphRange(forCharacterRange: focus, actualCharacterRange: nil), in: v.textContainer)
                rect.origin.y += v.textContainerInset.top - v.bounds.height / 3
                rect.size.height = v.bounds.height
                v.scrollRectToVisible(rect, animated: false)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var shown: String?; var line: Int? }
}

// MARK: Images

/// Pinch and double-tap zoom, starting fitted to the screen.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> Scroller {
        let v = Scroller(image: image)
        return v
    }
    func updateUIView(_ v: Scroller, context: Context) {}

    final class Scroller: UIScrollView, UIScrollViewDelegate {
        private let imageView: UIImageView
        private var fitted: CGSize = .zero

        init(image: UIImage) {
            imageView = UIImageView(image: image)
            super.init(frame: .zero)
            imageView.contentMode = .scaleAspectFit
            addSubview(imageView)
            delegate = self
            maximumZoomScale = 8
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            let twice = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            twice.numberOfTapsRequired = 2
            addGestureRecognizer(twice)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != fitted, bounds.width > 0, bounds.height > 0 else { return }
            fitted = bounds.size
            zoomScale = 1
            imageView.frame = bounds
            contentSize = bounds.size
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
            if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
            let p = g.location(in: imageView)
            let w = bounds.width / 3, h = bounds.height / 3
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }
}

// MARK: PDF, web, everything else

private struct PDFPage: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.backgroundColor = .clear
        v.document = PDFDocument(url: url)
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {}
}

/// HTML and SVG from the local copy; it can read nothing else on the device.
/// Scripts stay on so interactive figures (Plotly, Bokeh) work.
private struct WebPage: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let v = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        v.isOpaque = false
        v.backgroundColor = .clear
        v.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return v
    }
    func updateUIView(_ v: WKWebView, context: Context) {}
}

private struct QuickLook: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UINavigationController {
        let q = QLPreviewController()
        q.dataSource = context.coordinator
        let nav = UINavigationController(rootViewController: q)
        nav.setNavigationBarHidden(true, animated: false)
        return nav
    }
    func updateUIViewController(_ c: UINavigationController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
