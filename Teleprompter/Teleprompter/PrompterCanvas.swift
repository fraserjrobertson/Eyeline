import UIKit

/// Lays the script out with TextKit, as lines.
final class ScriptLayout {
    struct Line {
        var rect: CGRect      // the whole line, spacing included
        var used: CGRect      // just the text
        var glyphs: NSRange
        var chars: NSRange
        var own: Bool         // a heading, speaker, direction, note or gap: never shares a row
    }

    let storage: NSTextStorage
    let manager = NSLayoutManager()
    let container: NSTextContainer
    private(set) var lines: [Line] = []
    private(set) var height: CGFloat = 0
    let width: CGFloat

    init(text: NSAttributedString, width: CGFloat) {
        self.width = width
        storage = NSTextStorage(attributedString: text)
        container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let all = manager.glyphRange(for: container)
        manager.enumerateLineFragments(forGlyphRange: all) { rect, used, _, glyphs, _ in
            let chars = self.manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let own = chars.length > 0 && self.storage.attribute(.tpOwnRow, at: chars.location, effectiveRange: nil) != nil
            self.lines.append(Line(rect: rect, used: used, glyphs: glyphs, chars: chars, own: own))
        }
        height = max(lines.last?.rect.maxY ?? 0, manager.usedRect(for: container).height)
    }

    /// The line holding character `c`.
    func line(forChar c: Int) -> Int {
        var lo = 0, hi = lines.count - 1, found = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].chars.location <= c { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    /// The first line whose top is at or below `y`.
    func line(atOrBelow y: CGFloat) -> Int {
        var lo = 0, hi = lines.count
        while lo < hi { let mid = (lo + hi) / 2; if lines[mid].rect.minY < y { lo = mid + 1 } else { hi = mid } }
        return min(lo, max(0, lines.count - 1))
    }

    /// The last line starting at or above `y`.
    func line(at y: CGFloat) -> Int {
        var lo = 0, hi = lines.count - 1, found = 0
        while lo <= hi { let mid = (lo + hi) / 2; if lines[mid].rect.minY <= y { found = mid; lo = mid + 1 } else { hi = mid - 1 } }
        return found
    }
}

/// One line of the script, drawn into its own layer so it can be moved and scaled on its own.
private final class LineLayer: CALayer {
    weak var canvas: PrompterCanvas?
    var index = 0
    override func draw(in ctx: CGContext) {
        UIGraphicsPushContext(ctx)
        canvas?.drawLine(index, in: ctx)
        UIGraphicsPopContext()
    }
    override func action(forKey event: String) -> CAAction? { nil }   // no implicit animations
}

/// The prompter's text: shows the script, scrolls it (by itself, by hand or following your voice),
/// dims the words already read, and in eye contact mode lets the script flow from small and full
/// width at the bottom to big and centred under the camera at the top.
final class PrompterCanvas: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    // What the prompter tells its owner
    var onTap: (() -> Void)?
    var onSwipe: ((Int) -> Void)?                    // +1 right, -1 left
    var onPinch: ((UIGestureRecognizer.State, CGFloat) -> Void)?
    var onReachedEnd: (() -> Void)?
    var onUserScroll: (() -> Void)?
    var onTick: (() -> Void)?
    var isDisplay = false                            // the copy on an external display: no touch
    var isMap = false                                // eye contact's map of the script, below the reading zone
    var onTapWord: ((Int) -> Void)?                  // map: a line was tapped

    /// In eye contact mode, the rest of the script: small and dim below the lines you're reading, so you can
    /// look ahead (or drag it to look further) and pick up anywhere, by tapping or simply reading it.
    lazy var map: PrompterCanvas = {
        let m = PrompterCanvas(frame: .zero)
        m.isMap = true
        m.alpha = 0.5
        m.isHidden = true
        m.onUserScroll = { [weak m] in m?.browseUntil = CACurrentMediaTime() + 4 }
        insertSubview(m, aboveSubview: scrollView)   // its own area takes its own touches
        return m
    }()
    private let mapFade = CAGradientLayer()
    private let zoneMask = CAGradientLayer()
    private var browseUntil: CFTimeInterval = 0
    private var mapWord = -1

    let scrollView = UIScrollView()
    private let content = UIView()
    private let guideLine = UIView()

    private(set) var layout: ScriptLayout?
    private var built: BuiltScript?
    private var settings = PrompterSettings()
    private var pendingWord: Int?
    private var layers: [Int: LineLayer] = [:]
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0

    // Motion
    var speed: CGFloat = 0                           // points a second while playing in Scroll mode
    var target: CGFloat?                             // where Listen wants the text; eased towards
    private(set) var readCount = 0

    // Layout numbers
    private(set) var insetX: CGFloat = 0
    private(set) var topPad: CGFloat = 0
    private var eye: Bool { settings.eyeContact && !isDisplay && !isMap }

    /// Where the front camera is, from where you're looking at the screen.
    enum CameraSide { case top, left, right }
    var cameraSide: CameraSide {
        #if targetEnvironment(macCatalyst)
        return .top   // a Mac's camera is always above the screen, however wide the window
        #else
        guard bounds.width > bounds.height else { return .top }
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: return .right
        default: return .left
        }
        #endif
    }
    private var lineHeight: CGFloat { CGFloat(settings.size * settings.lineSpacing) }
    /// How many lines show by the camera in eye contact: the one you're on and four after it, each fainter.
    private let zoneLines: CGFloat = 5
    private var zoneDepth: CGFloat { lineHeight * (zoneLines + 0.3) }

    var guideY: CGFloat {
        let h = scrollView.bounds.height
        if isMap { return 0 }
        // Eye contact: the line you're reading sits as close to the lens as the screen allows, just under
        // the Dynamic Island; on its side, the zone is centred on the camera's height, with the reading line just above it.
        if eye { return cameraSide == .top ? 4 : max(8, min(h / 2 - lineHeight * 1.5, h - zoneDepth - 8)) }
        switch settings.readingLine {
        case .top: return 16
        case .upper: return h * 0.22
        case .middle: return h * 0.40
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        scrollView.delegate = self
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.backgroundColor = .clear
        scrollView.decelerationRate = .normal
        addSubview(scrollView)
        scrollView.addSubview(content)
        guideLine.backgroundColor = UIColor(red: 1, green: 0.31, blue: 0.31, alpha: 0.55)
        guideLine.isUserInteractionEnabled = false
        addSubview(guideLine)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(tap)
        for dir in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = dir
            swipe.delegate = self
            scrollView.addGestureRecognizer(swipe)
        }
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        } else if window == nil {
            link?.invalidate(); link = nil
        }
    }

    // MARK: Loading

    /// Shows a (new or re-styled) script, staying on `word` if given.
    func load(_ built: BuiltScript, settings: PrompterSettings, keepWord word: Int?) {
        self.built = built
        self.settings = settings
        scrollView.isUserInteractionEnabled = !isDisplay
        pendingWord = word ?? (layout == nil ? nil : wordAtGuide())
        layout = nil
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func textWidth() -> CGFloat {
        let w = bounds.width
        let pad: CGFloat = w > 600 ? 40 : 20
        let side = max(pad, safeAreaInsets.left, safeAreaInsets.right)
        if isMap { return max(100, w - 40) }
        // A narrow column, so your eyes barely move side to side
        if eye { return cameraSide == .top ? max(160, min(w * 0.6, 320)) : max(160, min(w * 0.36, 340)) }
        return max(100, min(w * CGFloat(settings.width) / 100, w) - side * 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let top = isDisplay || isMap ? 0 : safeAreaInsets.top
        let frame = CGRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)
        if scrollView.frame != frame { scrollView.frame = frame }
        guideLine.frame = CGRect(x: 0, y: top + guideY, width: bounds.width, height: 2)
        guideLine.isHidden = isDisplay || isMap || eye
        guard let built, bounds.width > 0 else { return }
        let width = textWidth()
        if layout == nil || layout!.width != width || topPad != guideY {
            let keep = pendingWord ?? (layout == nil ? nil : wordAtGuide())
            pendingWord = nil
            layout = ScriptLayout(text: built.text, width: width)
            topPad = guideY
            for l in layers.values { l.removeFromSuperlayer() }
            layers = [:]
            applyReadDim(from: 0)
            insetX = columnX(width)
            let contentH = topPad + layout!.height + scrollView.bounds.height * 0.7
            content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentH)
            scrollView.contentSize = CGSize(width: bounds.width, height: contentH)
            if let keep, keep > 0 { scrollToWord(keep) } else { offset = min(offset, maxOffset) }
        }
        insetX = columnX(width)
        placeMap(width)
        render()
    }

    private func columnX(_ width: CGFloat) -> CGFloat {
        guard eye else { return (bounds.width - width) / 2 }
        switch cameraSide {
        case .top: return (bounds.width - width) / 2
        case .left: return safeAreaInsets.left + 12
        case .right: return bounds.width - safeAreaInsets.right - 12 - width
        }
    }

    /// The map goes below the reading zone (or beside it, on its side).
    private func placeMap(_ width: CGFloat) {
        guard !isMap, !isDisplay else { return }
        guard eye else {
            if map.superview != nil { map.isHidden = true }
            scrollView.layer.mask = nil
            return
        }
        map.isHidden = false
        let r: CGRect
        switch cameraSide {
        case .top:
            let y = scrollView.frame.minY + guideY + zoneDepth + 6
            r = CGRect(x: 0, y: y, width: bounds.width, height: bounds.height - y)
        case .left:
            let x = insetX + width + 20
            r = CGRect(x: x, y: 0, width: bounds.width - x - safeAreaInsets.right, height: bounds.height)
        case .right:
            r = CGRect(x: safeAreaInsets.left, y: 0, width: insetX - 20 - safeAreaInsets.left, height: bounds.height)
        }
        if map.frame != r { map.frame = r }
        // Only the zone's lines show by the camera: below that the text fades out before the map starts
        let zoneBottom = guideY + zoneDepth
        zoneMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        zoneMask.locations = [0, NSNumber(value: Double(max(0, zoneBottom - 12) / max(1, scrollView.bounds.height))),
                              NSNumber(value: Double(zoneBottom / max(1, scrollView.bounds.height)))]
        zoneMask.frame = scrollView.bounds
        scrollView.layer.mask = zoneMask
        // The map fades in at its top edge, so it reads as background to the lines by the camera
        mapFade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor]
        mapFade.locations = [0, 0.08, 1]
        mapFade.frame = map.bounds
        map.layer.mask = mapFade
    }

    // MARK: Positions

    var offset: CGFloat {
        get { scrollView.contentOffset.y }
        set { scrollView.contentOffset.y = max(0, min(maxOffset, newValue)) }
    }
    var maxOffset: CGFloat { max(0, scrollView.contentSize.height - scrollView.bounds.height) }

    /// The scroll position that puts word `i` on the reading line.
    func offset(forWord i: Int) -> CGFloat {
        guard let layout, let built, built.words.indices.contains(i) else { return 0 }
        return layout.lines[layout.line(forChar: built.words[i].range.location)].rect.minY
    }

    func offset(forChar c: Int) -> CGFloat {
        guard let layout, !layout.lines.isEmpty else { return 0 }
        return layout.lines[layout.line(forChar: c)].rect.minY
    }

    func scrollToWord(_ i: Int) { target = nil; pace = 0; offset = offset(forWord: i) }

    /// Listen's scroll position for word `i`: it glides through each line as the words go by, rather
    /// than stepping a whole line at a time. Half a line low at the start of a line, half high at the end.
    func listenOffset(forWord i: Int) -> CGFloat {
        guard let layout, let built, built.words.indices.contains(i) else { return 0 }
        let r = built.words[i].range
        let line = layout.lines[layout.line(forChar: r.location)]
        let glyphs = layout.manager.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
        let x = layout.manager.boundingRect(forGlyphRange: glyphs, in: layout.container).maxX
        let f = line.used.width > 0 ? max(0, min(1, (x - line.used.minX) / line.used.width)) : 0.5
        return line.rect.minY + (f - 0.5) * line.rect.height
    }

    /// Listen moved on: follow it at your reading pace rather than jumping each time words come in.
    func follow(_ y: CGFloat) {
        let now = CACurrentMediaTime()
        if target == nil { pace = 0 }
        if let t = target, let at = followedAt, y > t {
            let gap = now - at
            if gap > 0.08 && gap < 3 && y - t < lineHeight * 3 {
                pace = pace == 0 ? (y - t) / gap : pace * 0.75 + (y - t) / gap * 0.25
            }
        }
        followedAt = now
        target = y
    }
    private var pace: CGFloat = 0                    // Listen: points a second you're reading at
    private var followedAt: CFTimeInterval?

    /// The first word on (or after) the reading line.
    func wordAtGuide() -> Int {
        guard let built, !built.words.isEmpty else { return 0 }
        let y = offset - 5
        var lo = 0, hi = built.words.count
        while lo < hi { let mid = (lo + hi) / 2; if offset(forWord: mid) < y { lo = mid + 1 } else { hi = mid } }
        return min(lo, built.words.count - 1)
    }

    /// How far down the script the reading line is, as a word and a fraction of its line (for an external display).
    func readingPoint() -> (word: Int, fraction: CGFloat) {
        guard let layout, let built, !built.words.isEmpty else { return (0, 0) }
        let li = layout.line(at: offset)
        let line = layout.lines[li]
        let f = line.rect.height > 0 ? (offset - line.rect.minY) / line.rect.height : 0
        let w = built.words.firstIndex { $0.range.location >= line.chars.location } ?? 0
        return (w, f)
    }

    func show(word: Int, fraction: CGFloat) {
        guard let layout, let built, built.words.indices.contains(word) else { return }
        let line = layout.lines[layout.line(forChar: built.words[word].range.location)]
        offset = line.rect.minY + fraction * line.rect.height
    }

    /// Height of the text from the first spoken word to the last (for words-per-minute).
    func spokenHeight() -> CGFloat {
        guard let built, built.words.count > 1, let layout else { return 1 }
        return offset(forWord: built.words.count - 1) - offset(forWord: 0) + (layout.lines.first?.rect.height ?? 1)
    }

    // MARK: Reading progress (Listen)

    func setRead(_ count: Int) {
        guard count != readCount else { return }
        let from = min(count, readCount)
        readCount = count
        applyReadDim(from: from)
    }

    /// Where the words already read end (a character offset), so lines draw them dimmed.
    private var readChar = 0

    private func applyReadDim(from: Int) {
        guard let layout, let built else { return }
        readChar = readCount > 0 && readCount <= built.words.count ? NSMaxRange(built.words[readCount - 1].range) : 0
        // Redraw only the lines that changed
        let first = built.words.indices.contains(from) ? layout.line(forChar: built.words[from].range.location) : 0
        for (i, l) in layers where i >= first - 1 { l.setNeedsDisplay() }
    }

    // MARK: Drawing

    func drawLine(_ i: Int, in ctx: CGContext) {
        guard let layout, layout.lines.indices.contains(i) else { return }
        let line = layout.lines[i]
        ctx.translateBy(x: -(line.used.minX - Self.pad), y: -line.rect.minY)
        let end = NSMaxRange(line.chars)
        if readChar <= line.chars.location { return drawContent(line, layout) }
        if readChar >= end { ctx.setAlpha(0.35); return drawContent(line, layout) }
        // Read part-way along this line: the words already read are dimmed
        let readGlyphs = layout.manager.glyphRange(forCharacterRange: NSRange(location: line.chars.location, length: readChar - line.chars.location),
                                                   actualCharacterRange: nil)
        let split = layout.manager.boundingRect(forGlyphRange: readGlyphs, in: layout.container).maxX
        let big = line.rect.insetBy(dx: -2000, dy: -200)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: big.minX, y: big.minY, width: split - big.minX, height: big.height))
        ctx.setAlpha(0.35)
        drawContent(line, layout)
        ctx.restoreGState()
        ctx.saveGState()
        ctx.clip(to: CGRect(x: split, y: big.minY, width: big.maxX - split, height: big.height))
        drawContent(line, layout)
        ctx.restoreGState()
    }

    private func drawContent(_ line: ScriptLayout.Line, _ layout: ScriptLayout) {
        let m = layout.manager, s = layout.storage

        // Tags (speaker names, timings, labels) and note boxes go behind the text
        s.enumerateAttributes(in: line.chars) { attrs, range, _ in
            if attrs[.tpNote] != nil {
                let r = line.used.insetBy(dx: -10, dy: 0)
                let colour = BuiltScript.noteYellow
                colour.withAlphaComponent(0.08).setFill()
                UIBezierPath(roundedRect: r, cornerRadius: 4).fill()
                colour.setFill()
                UIRectFill(CGRect(x: r.minX, y: r.minY, width: 3, height: r.height))
            }
            if attrs[.tpRule] != nil {
                BuiltScript.sectionOrange.withAlphaComponent(0.35).setFill()
                UIRectFill(CGRect(x: line.used.minX, y: line.rect.minY + 1, width: max(line.used.width, 60), height: 1))
            }
            let outline = attrs[.tpPill] as? UIColor, fill = attrs[.tpPillFill] as? UIColor
            guard outline != nil || fill != nil, let font = attrs[.font] as? UIFont else { return }
            let glyphs = m.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let box = m.boundingRect(forGlyphRange: glyphs, in: layout.container)
            // Round the capitals (tags are upper case), with even room above and below
            let baseline = line.rect.minY + m.location(forGlyphAt: glyphs.location).y
            let padY = font.pointSize * 0.32
            let r = CGRect(x: box.minX, y: baseline - font.capHeight - padY,
                           width: box.width, height: font.capHeight + padY * 2)
            let path = UIBezierPath(roundedRect: r, cornerRadius: r.height / 2)
            if let fill { fill.setFill(); path.fill() }
            if let outline { outline.setStroke(); path.lineWidth = max(1.5, font.pointSize * 0.09); path.stroke() }
        }
        m.drawBackground(forGlyphRange: line.glyphs, at: .zero)
        m.drawGlyphs(forGlyphRange: line.glyphs, at: .zero)
    }

    private static let pad: CGFloat = 10   // room round each line for tag outlines

    private func layer(for i: Int) -> LineLayer {
        if let l = layers[i] { return l }
        let l = LineLayer()
        l.canvas = self
        l.index = i
        l.contentsScale = window?.screen.scale ?? UIScreen.main.scale
        l.anchorPoint = .zero
        l.needsDisplayOnBoundsChange = true
        content.layer.addSublayer(l)
        layers[i] = l
        l.setNeedsDisplay()
        return l
    }

    /// Natural place of line `i` in the scrolling content.
    private func naturalFrame(_ i: Int) -> CGRect {
        let line = layout!.lines[i]
        return CGRect(x: insetX + line.used.minX - Self.pad, y: topPad + line.rect.minY,
                      width: line.used.width + Self.pad * 2, height: line.rect.height)
    }

    /// Puts the visible lines in place (and takes away the rest).
    private func render() {
        guard let layout, !layout.lines.isEmpty else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if eye { zone(); return }
        let h = scrollView.bounds.height
        let first = layout.line(atOrBelow: offset - topPad - h * 0.5)
        let last = layout.line(atOrBelow: offset - topPad + h * 1.5)
        var keep = Set<Int>()
        for i in max(0, first - 1)...last {
            keep.insert(i)
            let l = layer(for: i)
            let f = naturalFrame(i)
            if l.bounds.size != f.size { l.bounds = CGRect(origin: .zero, size: f.size) }
            l.position = f.origin
            l.transform = CATransform3DIdentity
            l.opacity = 1
            l.isHidden = false
        }
        for (i, l) in layers where !keep.contains(i) { l.removeFromSuperlayer(); layers[i] = nil }
    }

    // MARK: Eye contact

    /// The line you're on is bright; the four after it step down in brightness; lines fade as they pass.
    private func zone() {
        guard let layout else { return }
        let lh = lineHeight
        let n = zoneLines
        let first = layout.line(atOrBelow: offset - lh * 2), last = layout.line(atOrBelow: offset + lh * (n + 1))
        var keep = Set<Int>()
        for i in first...last {
            let d = layout.lines[i].rect.minY - offset
            let a: CGFloat
            if d < 0 { a = max(0, 1 + d / (lh * 0.6)) }                      // read: fades as it leaves
            else if d < lh * 0.5 { a = 1 }                                     // the line you're on
            else {
                // Lines below step down smoothly: 0.72, 0.6, 0.48, 0.36, and the one past the zone fades in as it rises
                let k = (d - lh * 0.5) / lh                                    // 0 at the line you're on, 1 at the next…
                let step: (CGFloat) -> CGFloat = { j in j < 1 ? 1 : max(0, 0.84 - 0.12 * j) }
                let j = floor(k), t = k - j
                let lo: CGFloat = step(min(j, n - 1)), hi: CGFloat = step(min(j + 1, n - 1))
                let a0 = lo + (hi - lo) * t
                // A line only shows whole: one reaching past the zone fades out, rather than being cut by the edge
                let over = layout.lines[i].rect.maxY - offset - (zoneDepth - lh * 0.15)
                a = over > 0 ? a0 * max(0, 1 - over / (lh * 0.35)) : a0
            }
            guard a > 0.01 else { continue }
            keep.insert(i)
            let l = layer(for: i), f = naturalFrame(i)
            if l.bounds.size != f.size { l.bounds = CGRect(origin: .zero, size: f.size) }
            l.position = f.origin
            l.transform = CATransform3DIdentity
            l.opacity = Float(a)
            l.isHidden = false
        }
        for (i, l) in layers where !keep.contains(i) { l.removeFromSuperlayer(); layers[i] = nil }
    }

    /// Keeps the map starting just after the lines shown by the camera (unless you're browsing it).
    private func followMap() {
        guard eye, let layout, let built, !layout.lines.isEmpty, CACurrentMediaTime() > map.browseUntil, !map.touching else { return }
        let next = min(layout.lines.count - 1, layout.line(at: offset + 2) + Int(zoneLines))
        let c = layout.lines[next].chars.location
        let w = built.words.firstIndex { $0.range.location >= c } ?? built.words.count - 1
        if w != mapWord || map.target == nil && abs(map.offset - map.offset(forWord: w)) > 1 {
            mapWord = w
            map.target = map.offset(forWord: w)
        }
    }

    // MARK: Motion

    var touching: Bool { scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTick == 0 ? 0 : min(0.1, now - lastTick)
        lastTick = now
        if !touching && layout != nil {
            if speed > 0 {
                let next = offset + speed * dt
                if next >= maxOffset { offset = maxOffset; onReachedEnd?() } else { offset = next }
            } else if let t = target {
                let goal = max(0, min(maxOffset, t))
                let err = goal - offset
                if followedAt == nil || err > lineHeight * 4 || err < -lineHeight {
                    // A jump (skipped ahead, went back, or not Listen): ease straight there
                    if abs(err) > 0.5 { offset += err * min(1, dt * 5) } else { target = nil; followedAt = nil }
                } else {
                    // Keep moving at your pace, a little faster when behind, slowing when you stop
                    if now - (followedAt ?? now) > 1.2 { pace *= CGFloat(exp(-dt * 2.5)) }
                    let v = max(0, pace + err * 1.8)
                    offset = min(goal + lineHeight * 0.35, offset + v * dt)
                }
            }
        }
        if !isMap && !isDisplay { followMap() }
        onTick?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.layer.mask != nil {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            zoneMask.frame = scrollView.bounds
            CATransaction.commit()
        }
        if touching { target = nil; followedAt = nil; pace = 0; onUserScroll?() }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        render()
        CATransaction.commit()
    }

    // MARK: Gestures

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard isMap else { onTap?(); return }
        guard let layout, let built, !layout.lines.isEmpty else { return }
        let y = g.location(in: content).y - topPad
        let line = layout.lines[layout.line(at: y)]
        if let w = built.words.firstIndex(where: { $0.range.location >= line.chars.location }) {
            browseUntil = 0
            onTapWord?(w)
        }
    }
    @objc private func swiped(_ g: UISwipeGestureRecognizer) { onSwipe?(g.direction == .right ? 1 : -1) }
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard !isMap else { return }
        // While pinching, the text is simply zoomed; the new size is laid out properly when you let go.
        switch g.state {
        case .changed:
            // Zoom about the reading line, so the words you're on stay put
            let c = CGPoint(x: content.bounds.midX, y: content.bounds.midY), p = CGPoint(x: bounds.midX, y: offset + topPad)
            content.transform = CGAffineTransform(translationX: p.x - c.x, y: p.y - c.y)
                .scaledBy(x: g.scale, y: g.scale).translatedBy(x: c.x - p.x, y: c.y - p.y)
        case .ended, .cancelled, .failed: content.transform = .identity
        default: break
        }
        onPinch?(g.state, g.scale)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
