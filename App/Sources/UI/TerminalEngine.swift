import SwiftUI
import UIKit
import SwiftTerm
import HerdrKit

// MARK: Stream filter

/// Strips herdr's private sequences from the byte stream before SwiftTerm sees
/// them: OSC 7501 (status records) and CSI ?9001 h/l. Works across chunk
/// boundaries by holding back an incomplete trailing escape sequence.
/// Fast path: chunks without ESC are passed through untouched.
struct VTFilter {
    private var carry: [UInt8] = []
    private static let osc: [UInt8] = Array("\u{1b}]7501;".utf8)
    private static let csi: [UInt8] = Array("\u{1b}[?9001".utf8)
    private static let maxCarry = 64 * 1024

    mutating func reset() { carry.removeAll(keepingCapacity: true) }

    mutating func process(_ data: Data) -> [UInt8] {
        var buf: [UInt8]
        if carry.isEmpty {
            if !data.contains(0x1b) { return [UInt8](data) }
            buf = [UInt8](data)
        } else {
            buf = carry; buf.append(contentsOf: data); carry.removeAll(keepingCapacity: true)
        }
        var out: [UInt8] = []
        out.reserveCapacity(buf.count)
        let n = buf.count
        var i = 0
        while i < n {
            guard let esc = buf[i...].firstIndex(of: 0x1b) else { out.append(contentsOf: buf[i...]); break }
            out.append(contentsOf: buf[i..<esc])
            switch match(buf, at: esc) {
            case .osc:
                if let end = oscEnd(buf, from: esc + Self.osc.count) { i = end; continue }
                hold(buf, from: esc, into: &out); return out
            case .csi(let len):
                i = esc + len; continue
            case .partial:
                hold(buf, from: esc, into: &out); return out
            case .none:
                out.append(0x1b); i = esc + 1
            }
        }
        return out
    }

    private enum Match { case osc, csi(Int), partial, none }

    private func match(_ b: [UInt8], at s: Int) -> Match {
        let avail = b.count - s
        if prefix(b, s, Self.osc) { return avail >= Self.osc.count ? .osc : .partial }
        if prefix(b, s, Self.csi) {
            if avail < Self.csi.count + 1 { return .partial }
            let t = b[s + Self.csi.count]
            return t == UInt8(ascii: "h") || t == UInt8(ascii: "l") ? .csi(Self.csi.count + 1) : .none
        }
        return .none
    }

    /// True if b[s...] agrees with `p` for as many bytes as are available.
    private func prefix(_ b: [UInt8], _ s: Int, _ p: [UInt8]) -> Bool {
        let m = min(p.count, b.count - s)
        for k in 0..<m where b[s + k] != p[k] { return false }
        return true
    }

    /// Index just past the ST (ESC \) or BEL terminator.
    private func oscEnd(_ b: [UInt8], from: Int) -> Int? {
        var k = from
        while k < b.count {
            if b[k] == 0x07 { return k + 1 }
            if b[k] == 0x1b, k + 1 < b.count, b[k + 1] == 0x5c { return k + 2 }
            k += 1
        }
        return nil
    }

    private mutating func hold(_ b: [UInt8], from s: Int, into out: inout [UInt8]) {
        if b.count - s > Self.maxCarry { out.append(contentsOf: b[s...]); return }   // runaway: give up filtering
        carry = Array(b[s...])
    }
}

// MARK: Controller

/// Owns one terminal screen's stream and SwiftTerm view. Lives outside SwiftUI's
/// render path: store changes never touch the TerminalView.
@MainActor @Observable
final class TerminalController: NSObject, TerminalViewDelegate {
    enum Phase: Equatable {
        case attaching
        case live
        case ended(String)
        case restarting
        case lost
        case failed(String)
    }

    let address: String
    private(set) var phase: Phase = .attaching
    private(set) var fitToPhone = false
    private(set) var keyboardVisible = false
    var ctrlLatched = false { didSet { if viewportIfLoaded?.term.controlModifier != ctrlLatched { viewportIfLoaded?.term.controlModifier = ctrlLatched } } }
    var altLatched = false { didSet { if viewportIfLoaded?.term.metaModifier != altLatched { viewportIfLoaded?.term.metaModifier = altLatched } } }
    private(set) var gridSize: (cols: Int, rows: Int) = (0, 0)
    /// A file link or something that reads as a path was tapped (path, line).
    @ObservationIgnored var onOpenLink: ((TappedLink) -> Void)?

    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private var stream: TerminalStream?
    @ObservationIgnored private var filter = VTFilter()
    @ObservationIgnored private var pending = Data()
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private var followCaretUntil: Date = .distantPast
    @ObservationIgnored private var restoreSize: (cols: Int, rows: Int)?
    /// The phone had the program on its own grid and gave the size up (the app
    /// went inactive, or the desktop took it back). It takes its grid again
    /// when the phone is next used, not before: two screens asking for
    /// different sizes would redraw the program at every keystroke.
    @ObservationIgnored private var yieldedFit = false
    /// When this screen last asked for a size; the record still shows the old one for a moment after.
    @ObservationIgnored private var ownResize = Date.distantPast
    @ObservationIgnored private var active = false
    @ObservationIgnored private var attachTask: Task<Void, Never>?
    @ObservationIgnored private let observers = ObserverBag()
    @ObservationIgnored private var fontSize: CGFloat
    @ObservationIgnored private var viewportIfLoaded: TerminalViewport?
    @ObservationIgnored private var lastDark: Bool?
    @ObservationIgnored private var keyboardWanted = false
    @ObservationIgnored private let noKeyboard = UIView(frame: .zero)

    /// Settings → "Fit terminals to this screen": every terminal is resized to
    /// the phone's grid as soon as it is live, instead of mirroring the desktop.
    @ObservationIgnored var alwaysFit: Bool

    init(address: String, fontSize: CGFloat, alwaysFit: Bool = false) {
        self.address = address
        self.fontSize = fontSize
        self.alwaysFit = alwaysFit
        super.init()
    }

    /// Created on first use (cheap init; SwiftUI may re-create the struct holding us).
    var viewport: TerminalViewport {
        if let v = viewportIfLoaded { return v }
        let v = TerminalViewport(fontSize: fontSize)
        v.term.terminalDelegate = self
        v.onLayout = { [weak self] in self?.refit() }
        v.onScrollKey = { [weak self] up in self?.arrow(up ? "A" : "B") }
        v.onTapLink = { [weak self] link in self?.onOpenLink?(link) }
        v.onTap = { [weak self] in self?.reclaim() }
        viewportIfLoaded = v
        parkKeyboard()
        installObservers()
        return v
    }

    // MARK: Lifecycle

    func appear(store: AppStore) {
        self.store = store
        active = true
        if stream == nil, attachTask == nil, phase != .restarting { start() }
        else if phase == .restarting {
            // The restart may have finished while another screen was on top
            // (storeChanged is ignored while inactive): check again now.
            storeChanged(connected: store.phase == .connected, record: store.terminals[address])
        }
        else { stream?.focus(true) }
    }

    func disappear() {
        active = false
        attachTask?.cancel(); attachTask = nil
        if let s = stream {
            if fitToPhone, let r = restoreSize { s.resize(cols: r.cols, rows: r.rows) }
            s.focus(false)
            s.detach()
        }
        stream = nil
        fitToPhone = false
        restoreSize = nil
        yieldedFit = false
        if case .live = phase { phase = .attaching }
    }

    /// Leaving the app gives the desktop its size back (the app may never return
    /// to run `disappear()`); coming back re-applies the phone grid.
    func setSceneActive(_ on: Bool) {
        stream?.focus(on && active)
        if on { reclaim(); return }
        guard fitToPhone, let s = stream, let r = restoreSize else { return }
        resize(s, cols: r.cols, rows: r.rows)
        yield(cols: r.cols, rows: r.rows)
    }

    private func resize(_ s: TerminalStream, cols: Int, rows: Int) {
        ownResize = Date()
        s.resize(cols: cols, rows: rows)
    }

    /// The program is at a size that is not the phone's: draw it at that size.
    /// The grid always matches the program's, or its output lands in the
    /// wrong cells and the screen turns to scraps of words.
    private func yield(cols: Int, rows: Int) {
        yieldedFit = true
        fitToPhone = false
        restoreSize = nil
        setGrid(cols: cols, rows: rows)
    }

    /// The phone is in use again (the app came forward, a tap, a prompt
    /// sent, the keyboard): take the phone's grid back if it was given up.
    func reclaim() {
        guard yieldedFit else { return }
        yieldedFit = false
        if phase == .live, active { setFitToPhone(true) }
    }

    /// (Re)attach: reset the emulator, size the grid, attach.
    func start() {
        guard let store else { return }
        attachTask?.cancel()
        stream?.detach(); stream = nil
        let rec = store.terminals[address]
        // A reattach (after loss or backgrounding) starts at the desktop's size again.
        if fitToPhone { fitToPhone = false; restoreSize = nil }
        let cols = rec?.cols ?? 80
        let rows = rec?.rows ?? 24
        phase = .attaching
        resetEmulator()
        setGrid(cols: cols, rows: rows)

        #if DEBUG
        if AppStore.isDemo {
            feed(Data(DemoData.screen(for: address, record: rec)))
            phase = .live
            refit()
            return
        }
        #endif

        if let rec, !rec.isLive {
            phase = .ended(Self.reasonText(rec.raw))
            loadHistory()
            return
        }

        attachTask = Task { [weak self] in
            do {
                let s = try await store.attach(self?.address ?? "", cols: cols, rows: rows, observe: false)
                guard let self, !Task.isCancelled, self.active else { s.detach(); return }
                self.wire(s)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.attachTask = nil
                // The client fails pending calls before its disconnect callback
                // updates store.phase, so trust the error's kind too.
                let kind = (error as? HerdrError)?.kind
                if store.phase != .connected || kind == "lost" || kind == "closed" { self.phase = .lost }
                else if (error as? HerdrError)?.kind == "unavailable" {
                    // Lost keep:true program: the core restarts it; reattach after `restarted` (SPEC §2).
                    self.phase = .restarting
                } else { self.phase = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)") }
            }
        }
    }

    private func wire(_ s: TerminalStream) {
        attachTask = nil
        stream = s
        s.onData = { [weak self] d in self?.enqueue(d) }
        s.onClose = { [weak self] reason in self?.closed(reason) }
        s.onLost = { [weak self] in
            guard let self else { return }
            self.stream = nil
            self.phase = .lost
        }
        // The attach reply carries the authoritative size.
        let rc = s.record.cols, rr = s.record.rows
        if !fitToPhone, s.record.raw["cols"].int != nil, (rc, rr) != gridSize { setGrid(cols: rc, rows: rr) }
        s.focus(UIApplication.shared.applicationState == .active)
        phase = .live
        refit()
    }

    private func closed(_ reason: JSONValue) {
        stream = nil
        flush()
        // Decide from the CLOSE reason: the record lags (CLOSE outruns the `finished`
        // event, and store updates are coalesced), so its state can't be trusted here.
        let why = reason["reason"].string
        let keep = store?.terminals[address]?.raw["keep"].bool ?? false
        if why == "lost" || (why == "signaled" && keep) {
            phase = .restarting      // keep:true program restarting; reattach after `restarted`
        } else {
            phase = .ended(Self.reasonText(reason))
        }
    }

    /// Called when the store reconnects or this terminal's record changes.
    func storeChanged(connected: Bool, record: TerminalRecord?) {
        guard active else { return }
        switch phase {
        case .lost where connected:
            start()
        case .restarting:
            guard let record else { break }
            if !record.isLive {
                phase = .ended(Self.reasonText(record.raw))
            } else if !record.raw["pid"].isNull {
                // `lost` clears the pid; `restarted` sets a new one: only then is attach possible.
                start()
            }
        case .failed where connected && stream == nil && attachTask == nil:
            break   // user retries explicitly
        default:
            break
        }
    }

    /// Desktop resized the program: follow it so our next keystroke doesn't snap it back (SPEC §3).
    func recordSizeChanged(cols: Int, rows: Int) {
        guard cols > 0, rows > 0, (cols, rows) != gridSize else { return }
        if fitToPhone {
            // Our own request may not have reached the record yet: look again shortly.
            if Date().timeIntervalSince(ownResize) < 1.5 {
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1600))
                    guard let self, let r = self.store?.terminals[self.address] else { return }
                    self.recordSizeChanged(cols: r.cols, rows: r.rows)
                }
                return
            }
            // The desktop took the size back while this screen was fitted to
            // the phone. Follow it, on a fresh copy of the screen: what was
            // drawn since at the wrong width can't be put right.
            yield(cols: cols, rows: rows)
            if phase == .live { start() }
            return
        }
        setGrid(cols: cols, rows: rows)
        stream?.resize(cols: cols, rows: rows)
    }

    func retry() { start() }

    // MARK: Fit to phone

    func setFitToPhone(_ on: Bool) {
        guard on != fitToPhone else { return }
        fitToPhone = on
        if on {
            restoreSize = gridSize
            yieldedFit = false
            let g = phoneGrid()
            setGrid(cols: g.cols, rows: g.rows)
            ownResize = Date()
            stream?.resize(cols: g.cols, rows: g.rows)
        } else {
            let r = restoreSize ?? (store?.terminals[address]).map { ($0.cols, $0.rows) } ?? gridSize
            restoreSize = nil
            setGrid(cols: r.cols, rows: r.rows)
            stream?.resize(cols: r.cols, rows: r.rows)
        }
    }

    func setAlwaysFit(_ on: Bool) {
        guard on != alwaysFit else { return }
        alwaysFit = on
        if phase == .live { setFitToPhone(on) }
    }

    /// Keeps a fitted terminal on the phone's grid: turns fit on when the
    /// setting asks for it, and follows rotation, split view and font changes.
    private func refit() {
        guard active, phase == .live, let v = viewportIfLoaded, v.bounds.width > 0 else { return }
        if alwaysFit && !fitToPhone && !yieldedFit { setFitToPhone(true); return }
        guard fitToPhone else { return }
        let g = phoneGrid()
        guard g != gridSize else { return }
        setGrid(cols: g.cols, rows: g.rows)
        ownResize = Date()
        stream?.resize(cols: g.cols, rows: g.rows)
    }

    /// Settings → Terminal text, applied to an open terminal.
    func setFontSize(_ size: CGFloat) {
        guard size != fontSize else { return }
        fontSize = size
        guard let v = viewportIfLoaded else { return }
        v.setFontSize(size)
        refit()
    }

    private func phoneGrid() -> (cols: Int, rows: Int) {
        let v = viewport
        let w = max(v.bounds.width, 200) - 4
        let h = max(v.fullHeight, 200) - 4
        return (max(20, Int(w / v.cell.width)), max(8, Int(h / v.cell.height)))
    }

    private func setGrid(cols: Int, rows: Int) {
        gridSize = (cols, rows)
        viewport.setGrid(cols: cols, rows: rows, fitMode: fitToPhone)
    }

    // MARK: Output

    private func enqueue(_ d: Data) {
        pending.append(d)
        guard !flushScheduled else { return }
        flushScheduled = true
        // One feed per runloop turn, however many chunks arrived.
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let d = pending
        pending = Data()
        feed(d)
    }

    private func feed(_ d: Data) {
        let bytes = filter.process(d)
        guard !bytes.isEmpty else { return }
        viewport.term.feed(byteArray: bytes[...])
        if Date.now < followCaretUntil { viewport.scrollCaretIntoView() }
    }

    private func resetEmulator() {
        pending.removeAll()
        filter.reset()
        let t = viewport.term.getTerminal()
        t.resetToInitialState()
        viewport.term.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
    }

    private func loadHistory() {
        guard let store else { return }
        Task { [weak self] in
            guard let text = try? await store.read(self?.address ?? "", lines: 2000), let self else { return }
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            self.viewport.term.feed(text: normalized)
        }
    }

    func showHistory() {
        resetEmulator()
        loadHistory()
    }

    static func reasonText(_ j: JSONValue) -> String {
        let reason = j["reason"].string ?? "ended"
        if let sig = j["signal"].string ?? j["signal"].int.map(String.init) { return "\(reason), signal \(sig)" }
        if let code = j["exit_code"].int { return "\(reason) \(code)" }
        return reason
    }

    // MARK: Input

    func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        followCaretUntil = .now + 1.5
        stream?.write(Data(bytes))
    }

    func send(_ text: String) { send(Array(text.utf8)) }

    func arrow(_ dir: Character) {
        let app = viewport.term.getTerminal().applicationCursor
        send([0x1b, app ? 0x4f : 0x5b, UInt8(ascii: dir.unicodeScalars.first ?? "A")])
    }

    func paste() { viewport.term.paste(nil) }

    func showKeyboard() {
        reclaim()
        let t = viewport.term
        keyboardWanted = true
        if t.inputView != nil { t.inputView = nil; t.reloadInputViews() }
        _ = t.becomeFirstResponder()
    }

    func hideKeyboard() {
        keyboardWanted = false
        _ = viewport.term.resignFirstResponder()
        parkKeyboard()
    }

    /// Unless Settings says a tap opens the keyboard, the terminal keeps an
    /// empty input view: it can still take focus (copy menu, hardware keys)
    /// but the software keyboard only comes up from the keyboard button.
    private func parkKeyboard() {
        guard let t = viewportIfLoaded?.term, !keyboardWanted else { return }
        let tapOpens = UserDefaults.standard.bool(forKey: "terminalTapOpensKeyboard")
        if tapOpens, t.inputView != nil {
            t.inputView = nil
            t.reloadInputViews()
        } else if !tapOpens, t.inputView !== noKeyboard {
            t.inputView = noKeyboard
            t.reloadInputViews()
        }
    }

    // MARK: Appearance

    func applyTheme(dark: Bool) {
        guard lastDark != dark else { return }
        lastDark = dark
        viewport.applyTheme(dark: dark)
    }

    // MARK: TerminalViewDelegate

    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    nonisolated func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    nonisolated func clipboardRead(source: TerminalView) -> Data? { nil }

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        MainActor.assumeIsolated {
            self.send(bytes)
            if self.ctrlLatched { self.ctrlLatched = false }
            if self.altLatched { self.altLatched = false }
        }
    }

    /// Taps on links are read by PathTapper, which also sees the ones SwiftTerm
    /// leaves alone on a touch screen (any link the program did not mark).
    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}

    nonisolated func bell(source: TerminalView) {
        MainActor.assumeIsolated { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }

    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        guard let s = String(data: content, encoding: .utf8) else { return }
        MainActor.assumeIsolated { UIPasteboard.general.string = s }
    }

    // MARK: Keyboard tracking

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.tokens.append(nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let t = self.viewportIfLoaded?.term, t.isFirstResponder, t.inputView == nil else { return }
                self.keyboardVisible = true
                self.followCaretUntil = .now + 1
            }
        })
        observers.tokens.append(nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.keyboardVisible = false
                self.keyboardWanted = false
                self.parkKeyboard()
            }
        })
        observers.tokens.append(nc.addObserver(forName: .terminalViewControlModifierReset, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.ctrlLatched == true { self?.ctrlLatched = false } }
        })
        observers.tokens.append(nc.addObserver(forName: .terminalViewMetaModifierReset, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.altLatched == true { self?.altLatched = false } }
        })
    }

}

/// Removes NotificationCenter observers when the controller goes away.
final class ObserverBag {
    var tokens: [NSObjectProtocol] = []
    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

// MARK: Viewport

/// A zooming/panning scroll view around a fixed-grid TerminalView.
/// The TerminalView is laid out at exactly cols x rows cells of the render
/// font, so SwiftTerm's own size math lands on the program's real size;
/// zoom scales it to fit the phone (min ~7pt effective), pinch zooms, and
/// the scroll view pans when it doesn't fit.
final class TerminalViewport: UIScrollView, UIScrollViewDelegate {
    let term: TerminalView
    private(set) var cell = CGSize(width: 8, height: 17)
    private var fontSize: CGFloat
    /// Bounds changed (rotation, split view): the controller may re-fit the grid.
    var onLayout: (() -> Void)?
    /// A one-finger drag in a full-screen program without mouse support: true = up.
    var onScrollKey: ((Bool) -> Void)? { didSet { wheel.onKey = onScrollKey } }
    /// A tap landed on a file link or on text that reads as a path (path, line).
    var onTapLink: ((TappedLink) -> Void)? { didSet { taps.onLink = onTapLink } }
    var onTap: (() -> Void)? { didSet { taps.onTap = onTap } }
    private let wheel = WheelScroller()
    private let taps = PathTapper()
    private var cols = 0, rows = 0
    private var userZoomed = false
    private var fitMode = false
    private var lastBounds: CGSize = .zero
    /// Viewport height without the keyboard (for "fit to phone").
    private(set) var fullHeight: CGFloat = 0
    static let minReadablePoints: CGFloat = 7

    init(fontSize: CGFloat) {
        self.fontSize = fontSize
        term = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        super.init(frame: .zero)
        delegate = self
        bouncesZoom = true
        alwaysBounceVertical = false
        showsHorizontalScrollIndicator = true
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .herdr("background")
        clipsToBounds = true

        applyFont()
        term.inputAccessoryView = nil
        term.optionAsMetaKey = true
        term.allowMouseReporting = true
        term.keyboardAppearance = .default
        term.showsVerticalScrollIndicator = true
        term.changeScrollback(5000)
        addSubview(term)
        wheel.install(on: self)
        taps.install(on: self)
        applyTheme(dark: traitCollection.userInterfaceStyle != .light)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyTheme(dark: Bool) {
        let tokens = HerdrTheme.tokens(dark: dark)
        func ui(_ k: String) -> UIColor { UIColor(hex: tokens[k] ?? "#888888") }
        let palette: [SwiftTerm.Color] = (0..<16).map { i in
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            ui("ansi\(i)").getRed(&r, green: &g, blue: &b, alpha: &a)
            return SwiftTerm.Color(red: UInt16(r * 65535), green: UInt16(g * 65535), blue: UInt16(b * 65535))
        }
        term.installColors(palette)
        term.nativeForegroundColor = ui("terminal_foreground")
        term.nativeBackgroundColor = ui("background")
        term.caretColor = ui("cursor")
        term.selectedTextBackgroundColor = ui("selection")
        term.keyboardAppearance = dark ? .dark : .light
        backgroundColor = ui("background")
        term.setNeedsDisplay(term.bounds)
    }

    private func applyFont() {
        let f = HF.terminalFonts(size: fontSize)
        term.setFonts(normal: f.normal, bold: f.bold, italic: f.italic, boldItalic: f.boldItalic)
        // Measure the cell from SwiftTerm itself (it snaps to the pixel grid).
        let t = term.getTerminal()
        let opt = term.getOptimalFrameSize()
        if t.cols > 0, t.rows > 0, opt.width > 0 {
            cell = CGSize(width: opt.width / CGFloat(t.cols), height: opt.height / CGFloat(t.rows))
        }
    }

    func setFontSize(_ size: CGFloat) {
        guard size != fontSize else { return }
        fontSize = size
        applyFont()
        userZoomed = false
        layoutGrid()
    }

    func setGrid(cols: Int, rows: Int, fitMode: Bool) {
        guard cols > 0, rows > 0 else { return }
        let changed = cols != self.cols || rows != self.rows || fitMode != self.fitMode
        self.cols = cols; self.rows = rows
        if fitMode != self.fitMode { userZoomed = false }
        self.fitMode = fitMode
        guard changed else { return }
        layoutGrid()
    }

    private func layoutGrid() {
        guard cols > 0, rows > 0 else { return }
        let z = zoomScale
        zoomScale = 1
        // +0.5pt slack so floor(size / cell) lands exactly on cols x rows.
        term.frame = CGRect(x: 0, y: 0, width: CGFloat(cols) * cell.width + 0.5, height: CGFloat(rows) * cell.height + 0.5)
        contentSize = term.frame.size
        updateZoomLimits()
        zoomScale = userZoomed ? min(max(z, minimumZoomScale), maximumZoomScale) : defaultZoom
        updateRenderScale()
        centerContent()
    }

    private var fitWidthZoom: CGFloat {
        guard term.bounds.width > 0, bounds.width > 0 else { return 1 }
        return bounds.width / term.bounds.width
    }

    private var defaultZoom: CGFloat {
        if fitMode { return 1 }
        let readable = Self.minReadablePoints / fontSize
        return min(1, max(fitWidthZoom, readable))
    }

    private func updateZoomLimits() {
        minimumZoomScale = min(fitWidthZoom, defaultZoom, 1)
        maximumZoomScale = max(2.5, defaultZoom)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastBounds else { return }
        let widthChanged = bounds.width != lastBounds.width
        lastBounds = bounds.size
        if !term.isFirstResponder || fullHeight == 0 { fullHeight = bounds.height }
        updateZoomLimits()
        if widthChanged && !userZoomed { zoomScale = defaultZoom; updateRenderScale() }
        centerContent()
        scrollCaretIntoView()
        onLayout?()
    }

    /// Keep the cursor row visible (keyboard up, typing while zoomed).
    func scrollCaretIntoView() {
        guard contentSize.height > bounds.height || contentSize.width > bounds.width else { return }
        let buf = term.getTerminal().buffer
        let x = CGFloat(buf.x) * cell.width * zoomScale
        let y = CGFloat(buf.y) * cell.height * zoomScale
        let r = CGRect(x: x - 40, y: y - cell.height * 2, width: 80, height: cell.height * 4 * zoomScale)
        scrollRectToVisible(r.intersection(CGRect(origin: .zero, size: contentSize)), animated: false)
    }

    private func centerContent() {
        let dx = max(0, (bounds.width - contentSize.width) / 2)
        contentInset = UIEdgeInsets(top: 0, left: dx, bottom: 0, right: 0)
    }

    /// Re-rasterize at the zoomed resolution so text stays crisp.
    private func updateRenderScale() {
        let s = (window?.screen.scale ?? UIScreen.main.scale) * min(max(zoomScale, 0.5), 3)
        if abs(term.contentScaleFactor - s) > 0.01 {
            term.contentScaleFactor = s
            term.setNeedsDisplay(term.bounds)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { term }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerContent() }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        userZoomed = abs(scale - defaultZoom) > 0.02
        updateRenderScale()
    }

    func resetZoom() {
        userZoomed = false
        setZoomScale(defaultZoom, animated: true)
        updateRenderScale()
    }
}

// MARK: Drag to scroll

/// A full-screen program (Claude Code, vim, less) keeps no scrollback in the
/// emulator, so a drag has nothing to scroll; SwiftTerm would report it as a
/// mouse drag, which the program takes as a text selection. This turns a
/// one-finger vertical drag into what a desktop wheel sends: wheel events when
/// the program asked for the mouse, arrow keys otherwise. A shell's own
/// scrollback still scrolls natively, and two fingers still pan a zoomed view.
/// Finds the file path under a tap. It rides along with SwiftTerm's own
/// taps (web links, focus) without taking them over, and works whether or
/// not the terminal has focus.
@MainActor
final class PathTapper: NSObject, UIGestureRecognizerDelegate {
    private weak var viewport: TerminalViewport?
    var onLink: ((TappedLink) -> Void)?
    /// Any tap on the terminal, link or not.
    var onTap: (() -> Void)?

    func install(on viewport: TerminalViewport) {
        self.viewport = viewport
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        viewport.term.addGestureRecognizer(tap)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    /// What a program draws beside its text: blanks, and the lines of a box or a quote bar.
    nonisolated private static func margin(_ c: Character) -> Bool {
        c == " " || c == "\0" || c.unicodeScalars.allSatisfy { (0x2500...0x259F).contains($0.value) }
    }

    /// The word at (col, row) carried across the lines a program broke it
    /// over, or nil when it sits on one line. Only a word longer than any of
    /// its lines had room for counts: it can't have fit on one, so the break
    /// is inside it and not between two words.
    nonisolated static func broken(col: Int, row: Int, cols: Int, line: (Int) -> [Character]) -> String? {
        func ink(_ l: [Character]) -> Range<Int>? {
            guard let a = l.firstIndex(where: { !margin($0) }), let b = l.lastIndex(where: { !margin($0) }) else { return nil }
            return a..<(b + 1)
        }
        // A line runs on into the next when it reaches the right edge, give or take a few cells.
        func full(_ l: [Character]) -> Bool { (l.lastIndex(where: { $0 != " " && $0 != "\0" }) ?? -1) + 5 >= cols }
        let here = line(row)
        guard col < here.count, !margin(here[col]), let span = ink(here) else { return nil }
        var a = col, b = col
        while a > span.lowerBound, !margin(here[a - 1]) { a -= 1 }
        while b + 1 < span.upperBound, !margin(here[b + 1]) { b += 1 }
        var word = String(here[a...b]), room = span.count, joined = false

        var open = b + 1 == span.upperBound && full(here), r = row
        while open, r - row < 4 {
            let next = line(r + 1)
            guard let n = ink(next) else { break }
            var e = n.lowerBound
            while e + 1 < n.upperBound, !margin(next[e + 1]) { e += 1 }
            word += String(next[n.lowerBound...e])
            joined = true
            room = max(room, n.count)
            open = e + 1 == n.upperBound && full(next)
            r += 1
        }
        open = a == span.lowerBound
        r = row
        while open, r > 0, row - r < 4 {
            let prev = line(r - 1)
            guard full(prev), let n = ink(prev) else { break }
            var s = n.upperBound - 1
            while s > n.lowerBound, !margin(prev[s - 1]) { s -= 1 }
            word = String(prev[s..<n.upperBound]) + word
            joined = true
            room = max(room, n.count)
            open = s == n.lowerBound
            r -= 1
        }
        return joined && word.count > room ? word : nil
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, let viewport else { return }
        onTap?()
        guard let onLink else { return }
        let term = viewport.term
        let t = term.getTerminal()
        // The terminal view is itself a scroll view, so a point in it is in
        // buffer rows (history included), not screen rows.
        let p = g.location(in: term)
        let col = min(max(Int(p.x / max(viewport.cell.width, 1)), 0), max(t.cols - 1, 0))
        let row = max(Int(p.y / max(viewport.cell.height, 1)), 0)
        func line(_ r: Int) -> [Character] {
            // The end column is not included, so it is one past the last cell.
            Array(t.getText(start: Position(col: 0, row: r), end: Position(col: t.cols, row: r)))
        }
        // A link the program broke across lines, as Claude Code does at the
        // width of its own text.
        if let word = Self.broken(col: col, row: row, cols: t.cols, line: line), let link = TappedLink.parse(word) {
            onLink(link)
            return
        }
        // A link the program marked itself (its text need not be the address).
        if let marked = t.link(at: .buffer(Position(col: col, row: row)), mode: .explicitOnly), let link = TappedLink.parse(marked) {
            onLink(link)
            return
        }
        // The word under the finger: a web address, machine:/path, or a path.
        let chars = line(row)
        guard col < chars.count, !Self.margin(chars[col]) else { return }
        var a = col, b = col
        while a > 0, !Self.margin(chars[a - 1]) { a -= 1 }
        while b + 1 < chars.count, !Self.margin(chars[b + 1]) { b += 1 }
        if let link = TappedLink.parse(String(chars[a...b])) { onLink(link) }
    }
}

final class WheelScroller: NSObject, UIGestureRecognizerDelegate {
    private weak var viewport: TerminalViewport?
    private var remainder: CGFloat = 0
    var onKey: ((Bool) -> Void)?

    func install(on viewport: TerminalViewport) {
        self.viewport = viewport
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        viewport.term.addGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let viewport, let pan = g as? UIPanGestureRecognizer else { return false }
        let t = viewport.term.getTerminal()
        guard t.mouseMode != .off || t.isCurrentBufferAlternate else { return false }
        let v = pan.velocity(in: viewport.term)
        return abs(v.y) > abs(v.x)
    }

    /// Every other pan on the terminal (SwiftTerm's mouse drag, both scroll
    /// views) waits for this one to decline.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let viewport else { return }
        let term = viewport.term
        switch g.state {
        case .began:
            remainder = 0
            g.setTranslation(.zero, in: term)
        case .changed:
            remainder += g.translation(in: term).y
            g.setTranslation(.zero, in: term)
            let row0 = max(viewport.cell.height, 8)
            // Settings → Scroll speed: lines sent per row of finger travel.
            let speed = UserDefaults.standard.object(forKey: "terminalScrollSpeed") as? Double ?? 1.5
            let step = row0 / CGFloat(min(max(speed, 0.5), 8))
            let lines = Int(remainder / step)
            guard lines != 0 else { return }
            remainder -= CGFloat(lines) * step
            let t = term.getTerminal()
            let up = lines > 0      // finger moves down: show earlier output
            let p = g.location(in: term)
            let col = min(max(Int(p.x / max(viewport.cell.width, 1)), 0), max(t.cols - 1, 0))
            let row = min(max(Int(p.y / row0), 0), max(t.rows - 1, 0))
            for _ in 0..<min(abs(lines), 60) {
                if t.mouseMode != .off {
                    let flags = t.encodeButton(button: up ? 4 : 5, release: false, shift: false, meta: false, control: false)
                    t.sendEvent(buttonFlags: flags, x: col, y: row)
                } else {
                    onKey?(up)
                }
            }
        default:
            break
        }
    }
}

// MARK: SwiftUI bridge

struct TerminalHost: UIViewRepresentable {
    let controller: TerminalController
    @Environment(\.colorScheme) private var scheme

    func makeUIView(context: Context) -> TerminalViewport {
        let v = controller.viewport
        controller.applyTheme(dark: scheme == .dark)
        return v
    }

    func updateUIView(_ v: TerminalViewport, context: Context) {
        controller.applyTheme(dark: scheme == .dark)   // no-op unless the scheme flipped
    }
}
