import UIKit

// MARK: - Sorting a script into its parts

/// What one line of a script is: words to say, a heading, a speaker, a direction, a note or a gap.
struct LineKind {
    enum Kind { case say, blank, head, dir, note, who, mode }
    var kind: Kind
    var numbered = false                // a heading like "Video 3: …" or "Part two"
    var camera = false                  // a mode line: on camera (true) or voiceover (false)
    var title: String?, body: String?, label: String?
    var name: String?, aside: String?   // a speaker on a line of their own
    var time: String?, who: String?     // a timing or speaker at the start of a line of words
}

private func re(_ pattern: String, _ ignoreCase: Bool = false) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: ignoreCase ? [.caseInsensitive] : [])
}

extension NSRegularExpression {
    func test(_ s: String) -> Bool { firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
    /// The whole match and its groups (nil where a group didn't take part).
    func groups(_ s: String) -> [String?]? {
        guard let m = firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } }
    }
    /// Splits `s` around every match, keeping the matches (like a JavaScript split with a group).
    func splitKeeping(_ s: String) -> [String] {
        var out: [String] = [], last = s.startIndex
        for m in matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range, in: s) else { continue }
            out.append(String(s[last..<r.lowerBound])); out.append(String(s[r])); last = r.upperBound
        }
        out.append(String(s[last...]))
        return out
    }
}

enum ScriptSorter {
    // Words that start a line which is for the presenter, not the audience ("SFX: applause").
    static let dirWords = "action|direction|directions|cue|sfx|fx|sound|music|b-?roll|graphics?|on-?screen|lower third|super|slides?|visuals?|" +
        "camera|cam|shot|transition|stage|props?|lighting|lights|audio|video|ost|insert|cutaway|screen|demo"
    static let noteWords = "notes?|tip|reminder|remember|todo|to do|nb|n\\.b\\.|producer|director|comment"
    static let dirLine = re("^(\(dirWords))\\s*(\\d+)?\\s*[:–—-]\\s*(.*)$", true)
    static let noteLine = re("^(\(noteWords))\\s*[:–—-]\\s*(.*)$", true)
    static let transition = re("^(CUT TO|FADE (IN|OUT|TO BLACK)|DISSOLVE TO|SMASH CUT( TO)?|MATCH CUT( TO)?|BACK TO|INTERCUT|END|THE END)\\b[^a-z]*$")
    static let slug = re("^(INT|EXT|INT\\.?/EXT|I/E)[.\\s]")
    static let numbered = re("^(scene|part|section|chapter|act|segment|module|lesson|step|video|episode|clip|take|short|reel|film|story|topic|item)\\s+([\\divxlc]+|one|two|three|four|five|six|seven|eight|nine|ten)\\b\\s*([:.–—-]\\s*.*)?$", true)
    /// How a part is filmed: to camera, or as a voiceover over other pictures ("FACE: open", "VOICEOVER", "VO").
    static let modeLine = re("^(face|on[- ]?camera|to[- ]?camera|piece to camera|ptc|in[- ]vision|sync|voice[- ]?over|v\\.?o\\.?|narration|oov|out of vision|b-?roll)" +
                             "\\s*(?:[:–—-]\\s*|\\()?\\s*(open|opening|close|closing|intro|outro|start|end|middle|cont(?:inued|'?d)?|\\d{1,2})?\\)?\\s*[:.]?$", true)
    static let voiceMode = re("^(voice|v\\.?o|narration|oov|out of vision|b-?roll)", true)
    /// Lines telling the presenter how to read the script, rather than words to read.
    static let readingNote = re("\\b(read only|only read|do not read|don[’']?t read|not (to be )?read( aloud| out)?|(are|is)(n[’']?t| not) (to be )?read|" +
                                "cues? (in|are in) (square |round )?brackets|in (square |round )?brackets (are|is)|what[’']?s on screen|on-screen cues?|presenter notes?)\\b", true)

    static func mode(_ t: String) -> LineKind? {
        guard let m = modeLine.groups(t), let w = m[1] else { return nil }
        var k = LineKind(kind: .mode)
        k.camera = !voiceMode.test(w)
        k.label = k.camera ? "On camera" : (w.lowercased().contains("roll") ? "B-roll" : "Voiceover")
        k.aside = m[2]
        return k
    }
    static let instruction = re("^(pause|beat|breathe|take a (breath|beat|pause)|smile|nod|applause|laugh(ter)?|look (at|into|to) (the )?(camera|lens|audience|screen)|turn to (the )?(camera|screen|audience)|next slide|change slide|advance slide|slow down|speed up|wait for .{1,30}|hold for .{1,20})[\\s.!…]*$", true)
    static let cueWords = re("^(pause|long pause|short pause|beat|breath|breathe|smile|smiles|laugh|laughs|laughing|chuckle|sigh|sighs|nod|nods|look up|look at camera|slow|slower|faster|slowly|emphasis|emphasise|emphasize|louder|softer|quietly|whisper|whispers|gesture|point|click|next slide|wait|applause|beat\\.|cont'?d|v\\.?o\\.?|o\\.?s\\.?|o\\.?c\\.?|off|aside|to camera|to audience|pointing.*|gestur.*|holding up.*|holds up.*|walks.*|turns.*)$", true)
    static let roles = re("^(host|co-?host|presenter|narrator|guest|interviewer|interviewee|moderator|panel(l)?ist|speaker\\s*\\d*|voice-?over|vo|q|a|question|answer|you|me|both|all|everyone)$", true)
    static let speaker = re("^([A-Z][\\p{L}.'’-]*(?:\\s+[A-Z][\\p{L}.'’-]*){0,2}|[A-Z]{1,3}\\d?)(\\s*\\([^)]*\\))?\\s*:\\s+(\\S.*)$")
    static let timecode = re("^\\(?\\[?(\\d{1,2}:\\d{2}(?::\\d{2})?(?:\\s*[-–—]\\s*\\d{1,2}:\\d{2}(?::\\d{2})?)?)\\]?\\)?\\s*[-–—|]?\\s*")
    static let mdHeading = re("^#{1,3}\\s+(.+)$")
    static let trailingParen = re("\\s*\\(([^)]*)\\)$")
    static let hasLetter = re("\\p{L}")
    static let hasUpper = re("\\p{Lu}")
    static let hasLower = re("\\p{Ll}")
    static let letters = re("[^\\p{L}]")

    static func isCaps(_ t: String) -> Bool {
        hasUpper.test(t) && !hasLower.test(t) &&
            letters.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "").count >= 2
    }

    static func isCue(_ inner: String) -> Bool {
        let t = inner.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && (cueWords.test(t) || re("^(slide|clip|vt|video|graphic|sfx|music)\\b", true).test(t) ||
            (isCaps(t) && t.count > 1 && !re("^[A-Z]{2,5}$").test(t)))
    }

    private static func words(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }
    private static func endsWith(_ s: String, _ chars: String) -> Bool { s.last.map { chars.contains($0) } ?? false }

    /// Decides what every line is. Two passes: the first counts likely speaker names, because a name
    /// becomes a speaker only if it is used that way more than once (or is plainly a role, or in capitals).
    static func sort(_ lines: [String], smart: Bool) -> [LineKind] {
        let lettered = lines.filter { hasLetter.test($0) }
        let mostlyCaps = Double(lettered.filter(isCaps).count) > Double(lettered.count) * 0.5   // a script typed in capitals
        var said: [String: Int] = [:], alone: [String: Int] = [:]
        for (n, l) in lines.enumerated() {
            let t = l.trimmingCharacters(in: .whitespaces)
            if let m = speaker.groups(t), let who = m[1], !dirLine.test(t), !noteLine.test(t) { said[who.lowercased(), default: 0] += 1 }
            let name = re("\\s*\\([^)]*\\)$").stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
            let nextHasText = n + 1 < lines.count && !lines[n + 1].trimmingCharacters(in: .whitespaces).isEmpty
            if !mostlyCaps && isCaps(name) && words(name) <= 3 && !endsWith(name, ".!?:") && nextHasText { alone[name, default: 0] += 1 }
        }
        func isSpeaker(_ name: String) -> Bool { roles.test(name) || said[name.lowercased(), default: 0] >= 2 || (isCaps(name) && !mostlyCaps) }

        var kinds = lines.map { (line: String) -> LineKind in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return LineKind(kind: .blank) }
            let name = trailingParen.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
            let bare = mdHeading.groups(t)?[1]?.trimmingCharacters(in: .whitespaces) ?? t
            if smart, let m = mode(re("\\*\\*").stringByReplacingMatches(in: bare, range: NSRange(bare.startIndex..., in: bare), withTemplate: "")) { return m }
            if let md = mdHeading.groups(t), let title = md[1] {
                var h = LineKind(kind: .head, title: title.trimmingCharacters(in: .whitespaces))
                h.numbered = numbered.test(h.title ?? "")
                return h
            }
            if !smart {
                if t.hasPrefix("["), t.hasSuffix("]"), !t.dropFirst().dropLast().contains("]") { return LineKind(kind: .dir, body: String(t.dropFirst().dropLast())) }
                return LineKind(kind: .say)
            }
            if re("^(//|<<|>>)").test(t) && !re("^//\\s*$").test(t) {
                var b = re("^(//|<<|>>)\\s*").stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
                b = re("\\s*>>$").stringByReplacingMatches(in: b, range: NSRange(b.startIndex..., in: b), withTemplate: "")
                return LineKind(kind: .note, body: b)
            }
            if re("^\\[[^\\]]*\\]$|^\\([^)]*\\)$|^\\{[^}]*\\}$|^<[^>]*>$").test(t) {
                return LineKind(kind: .dir, body: String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces))
            }
            if numbered.test(t) && words(t) <= 14 && !endsWith(t, ".!?") {
                var h = LineKind(kind: .head, title: t); h.numbered = true; return h
            }
            if let m = noteLine.groups(t) { return LineKind(kind: .note, body: m[2], label: m[1]) }
            if let m = dirLine.groups(t) { return LineKind(kind: .dir, body: m[3], label: (m[1] ?? "") + (m[2].map { " " + $0 } ?? "")) }
            if transition.test(t) || instruction.test(t) { return LineKind(kind: .dir, body: t) }
            if slug.test(t) && isCaps(t) { return LineKind(kind: .head, title: t) }
            if alone[name, default: 0] >= 2 || (alone[name] != nil && roles.test(name)) {
                return LineKind(kind: .who, name: name, aside: trailingParen.groups(t)?[1])
            }
            if !mostlyCaps && isCaps(t) && words(t) <= 8 && !endsWith(t, ".!?,;") { return LineKind(kind: .head, title: t) }
            var r = LineKind(kind: .say)
            let tc = timecode.groups(t)
            let rest = tc.flatMap { $0[0] }.map { $0.count < t.count ? String(t.dropFirst($0.count)) : t } ?? t
            if let code = tc?[1], code.contains(":") { r.time = code }
            if let sp = speaker.groups(rest), let who = sp[1], isSpeaker(who), !dirLine.test(rest) {
                r.who = who
                r.aside = sp[2].map { String($0.trimmingCharacters(in: .whitespaces).dropFirst().dropLast()) }
            }
            return r
        }
        guard smart else { return kinds }
        // A script split into numbered pieces (Video 1, Video 2…) often opens with notes for the presenter:
        // anything before the first piece is shown as a note rather than read.
        let pieces = kinds.indices.filter { kinds[$0].kind == .head && kinds[$0].numbered }
        // Only when the pieces start at number one, and the opening is short, so a script that simply carries on
        // into "Part two" never loses its first part.
        let firstIsOne = pieces.first.flatMap { kinds[$0].title }.flatMap { numbered.groups($0)?[2] }
            .map { ["1", "one", "i", "01"].contains($0.lowercased()) } ?? false
        let opening = pieces.first.map { f in (0..<f).filter { kinds[$0].kind == .say }.reduce(0) { $0 + words(lines[$1]) } } ?? 0
        if pieces.count >= 2, firstIsOne, opening <= 200, let first = pieces.first {
            for i in 0..<first where kinds[i].kind == .say || kinds[i].kind == .head {
                let isTitle = kinds[i].kind == .head
                kinds[i] = LineKind(kind: .note, body: isTitle ? kinds[i].title : lines[i].trimmingCharacters(in: .whitespaces),
                                    label: isTitle ? "Title" : "About this script")
            }
        }
        // Lines that say how to read the script ("cues in brackets are what's on screen; read only the plain lines")
        for i in kinds.indices where kinds[i].kind == .say && kinds[i].who == nil && words(lines[i]) <= 80 && readingNote.test(lines[i]) {
            kinds[i] = LineKind(kind: .note, body: lines[i].trimmingCharacters(in: .whitespaces), label: "Reading note")
        }
        // …and act on what they say: if the script says its bracketed cues are what's on screen, label them so
        let notes = kinds.indices.filter { kinds[$0].kind == .note }.map { lines[$0] }.joined(separator: " ")
        if re("bracket", true).test(notes) && re("on[- ]?screen|what[’']?s shown|visuals?|b-?roll|graphics?", true).test(notes) {
            for i in kinds.indices where kinds[i].kind == .dir && kinds[i].label == nil && lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("[") {
                kinds[i].label = "On screen"
            }
        }
        return kinds
    }

    /// True if the script marks which parts are to camera and which are voiceover.
    static func hasModes(_ kinds: [LineKind]) -> Bool { kinds.contains { $0.kind == .mode } }
}

// MARK: - The script, ready to show

extension NSAttributedString.Key {
    static let tpWord = NSAttributedString.Key("tpWord")        // Int: index of a spoken word
    static let tpOwnRow = NSAttributedString.Key("tpOwnRow")    // Bool: heading, speaker, direction, note or gap
    static let tpPill = NSAttributedString.Key("tpPill")        // UIColor: outline drawn round a tag
    static let tpPillFill = NSAttributedString.Key("tpPillFill")
    static let tpNote = NSAttributedString.Key("tpNote")        // Bool: note box behind the line
    static let tpRule = NSAttributedString.Key("tpRule")        // Bool: section rule above the line
}

struct ScriptWord {
    let range: NSRange       // in the shown text
    let norm: String         // lower case, letters and digits only, for matching speech
    let source: Int          // where it starts in the script as typed (UTF-16), for returning to the same place
    let endsSentence: Bool
}

struct ScriptSection {
    let title: String
    let char: Int            // where its heading starts in the shown text
    let source: Int
}

/// Builds the text shown in the prompter from a script, remembering every spoken word.
struct BuiltScript {
    let text: NSAttributedString
    let words: [ScriptWord]
    let sections: [ScriptSection]
    let summary: String
    let hasModes: Bool       // marks which parts are on camera and which are voiceover

    static let directionBlue = UIColor(red: 0.42, green: 0.78, blue: 1, alpha: 1)
    static let noteYellow = UIColor(red: 1, green: 0.84, blue: 0.04, alpha: 1)
    static let sectionOrange = UIColor(red: 1, green: 0.62, blue: 0.23, alpha: 1)
    static let cameraGreen = UIColor(red: 0.2, green: 0.84, blue: 0.4, alpha: 1)
    static let voicePurple = UIColor(red: 0.78, green: 0.5, blue: 1, alpha: 1)
    static let speakerColours: [UIColor] = [
        UIColor(red: 1, green: 0.62, blue: 0.04, alpha: 1), UIColor(red: 0.39, green: 0.82, blue: 1, alpha: 1),
        UIColor(red: 0.75, green: 0.35, blue: 0.95, alpha: 1), UIColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 1),
        UIColor(red: 1, green: 0.39, blue: 0.51, alpha: 1), UIColor(red: 1, green: 0.84, blue: 0.04, alpha: 1),
    ]

    static func norm(_ w: String) -> String {
        String(w.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) })
    }

    static func font(_ size: CGFloat, _ weight: UIFont.Weight = .medium, italic: Bool = false, mono: Bool = false) -> UIFont {
        var f = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont.systemFont(ofSize: size, weight: weight)
        if italic, let d = f.fontDescriptor.withSymbolicTraits(.traitItalic) { f = UIFont(descriptor: d, size: size) }
        return f
    }

    /// `labelFloor` keeps tags, headings and directions readable when the text itself is small (the eye contact map).
    init(_ source: String, settings: PrompterSettings, centred: Bool, labelFloor: CGFloat = 0) {
        let F = CGFloat(settings.size), lh = CGFloat(settings.lineSpacing), ink = settings.ink.color
        func L(_ ratio: CGFloat) -> CGFloat { max(F * ratio, labelFloor) }
        let out = NSMutableAttributedString()
        var words: [ScriptWord] = [], sections: [ScriptSection] = []
        var heads = 0, dirs = 0, notes = 0, modes = 0, current: Bool? = nil, speakers = Set<String>(), colours: [String: UIColor] = [:]
        let lines = source.components(separatedBy: "\n")
        let kinds = ScriptSorter.sort(lines, smart: settings.smart)
        let align: NSTextAlignment = centred ? .center : .natural

        func para(_ lineHeight: CGFloat, before: CGFloat = 0, after: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.alignment = align
            p.minimumLineHeight = lineHeight; p.maximumLineHeight = lineHeight
            p.paragraphSpacingBefore = before; p.paragraphSpacing = after
            p.lineBreakMode = .byWordWrapping
            return p
        }
        let sayStyle = para(F * lh)
        // Text sits at the bottom of a tall line; lift it so it's centred in the line instead.
        let lift = max(0, (F * lh - F * 1.2) / 2)
        func colourOf(_ name: String) -> UIColor {
            if let c = colours[name.lowercased()] { return c }
            let c = Self.speakerColours[colours.count % Self.speakerColours.count]
            colours[name.lowercased()] = c
            return c
        }
        func append(_ s: String, _ attrs: [NSAttributedString.Key: Any]) { out.append(NSAttributedString(string: s, attributes: attrs)) }
        func endParagraph(_ style: NSParagraphStyle, own: Bool) {
            var a: [NSAttributedString.Key: Any] = [.paragraphStyle: style, .font: Self.font(F)]
            if own { a[.tpOwnRow] = true }
            append("\n", a)
        }
        // A small tag with a coloured outline (speaker names, timings) or a filled background (labels).
        func tag(_ s: String, size: CGFloat, weight: UIFont.Weight, colour: UIColor, fill: UIColor? = nil, mono: Bool = false,
                 style: NSParagraphStyle, own: Bool, baseline: CGFloat) {
            var a: [NSAttributedString.Key: Any] = [
                .font: Self.font(size, weight, mono: mono), .foregroundColor: colour, .kern: size * 0.08,
                .paragraphStyle: style, .tpPill: colour, .baselineOffset: baseline,
            ]
            if let fill { a[.tpPillFill] = fill; a[.tpPill] = nil }
            if own { a[.tpOwnRow] = true }
            // Thin spaces either side leave room for the outline
            append("\u{2009}" + s + "\u{2009}", a)
            var gap = a; gap[.tpPill] = nil; gap[.tpPillFill] = nil
            append("\u{00A0}\u{00A0}", gap)
        }

        // The words of one line: formatting marks, cues in brackets and breath marks, and the words to say.
        func renderWords(_ line: String, at base: Int) {
            var b = false, i = false, u = false, hl = false   // formatting resets at each line so a stray * can't run on
            let splitter = settings.smart ? re("(\\[[^\\]]*\\]|\\([^)]*\\)|\\{[^}]*\\}|<<[^>]*>>|\\*\\*|__|==|\\*|\\s+)")
                                          : re("(\\[[^\\]]*\\]|\\*\\*|__|==|\\*|\\s+)")
            var queue = splitter.splitKeeping(line)
            var p = 0
            while !queue.isEmpty {
                let tok = queue.removeFirst()
                if tok.isEmpty { continue }
                let at = base + p
                p += (tok as NSString).length
                switch tok {
                case "**": b.toggle(); continue
                case "__": u.toggle(); continue
                case "==": hl.toggle(); continue
                case "*": i.toggle(); continue
                default: break
                }
                var a: [NSAttributedString.Key: Any] = [
                    .font: Self.font(F, b ? .heavy : .medium, italic: i), .foregroundColor: ink,
                    .paragraphStyle: sayStyle, .baselineOffset: lift,
                ]
                if u { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if hl { a[.backgroundColor] = UIColor(red: 1, green: 0.78, blue: 0, alpha: 0.35) }
                if tok.allSatisfy(\.isWhitespace) {
                    if !(u || hl) { a[.underlineStyle] = nil; a[.backgroundColor] = nil }
                    append(tok, a); continue
                }
                let isBracketCue = (tok.hasPrefix("[") && tok.hasSuffix("]")) || re("^(\\{.*\\}|<<.*>>)$").test(tok)
                if tok.hasPrefix("("), tok.hasSuffix(")"), !ScriptSorter.isCue(String(tok.dropFirst().dropLast())) {
                    // part of the sentence: read its words like any others
                    p -= (tok as NSString).length
                    queue.insert(contentsOf: re("(\\*\\*|__|==|\\*|\\s+)").splitKeeping(tok), at: 0)
                    continue
                }
                if isBracketCue || (tok.hasPrefix("(") && tok.hasSuffix(")")) {
                    guard settings.showDirections else { continue }
                    append(tok, [.font: Self.font(L(0.55), .regular, italic: true), .foregroundColor: Self.directionBlue,
                                 .paragraphStyle: sayStyle, .baselineOffset: lift + F * 0.12])
                    continue
                }
                if settings.smart, ["/", "//", "|", "||"].contains(tok) {
                    guard settings.showDirections else { continue }
                    append(tok.count > 1 ? "‖" : "|", [.font: Self.font(L(0.6), .bold), .foregroundColor: Self.directionBlue,
                                                       .paragraphStyle: sayStyle, .baselineOffset: lift + F * 0.08])
                    continue
                }
                let n = Self.norm(tok)
                if !n.isEmpty {
                    a[.tpWord] = words.count
                    let ends = re("[.!?…][\"”’)\\]]*$").test(tok)
                    words.append(ScriptWord(range: NSRange(location: out.length, length: (tok as NSString).length), norm: n, source: at, endsSentence: ends))
                }
                append(tok, a)
            }
        }

        var off = 0   // UTF-16 offset of the line in the source
        for (n, line) in lines.enumerated() {
            defer { off += (line as NSString).length + 1 }
            let k = kinds[n]
            // Showing only the on-camera or only the voiceover parts: skip the rest (each section starts afresh)
            if k.kind == .head { current = nil }
            if k.kind == .mode { current = k.camera }
            if settings.parts != .all, let c = current, c != (settings.parts == .camera) { continue }
            // Headings, markers, cues and notes have their own spacing: a blank line next to them only adds a gap
            if k.kind == .blank {
                let near: (Int) -> Bool = { j in kinds.indices.contains(j) && [.head, .mode, .dir, .note, .who].contains(kinds[j].kind) }
                if near(n - 1) || near(n + 1) { continue }
            }
            switch k.kind {
            case .mode:
                modes += 1
                let size = L(0.4), colour = k.camera ? Self.cameraGreen : Self.voicePurple
                let style = para(size * 2.4, before: F * 0.3)
                let text = (k.camera ? "● " : "") + (k.label ?? "") + (k.aside.map { " · " + $0 } ?? "")
                tag(text.uppercased(), size: size, weight: .heavy, colour: colour, fill: colour.withAlphaComponent(0.2),
                    style: style, own: true, baseline: 0)
                endParagraph(style, own: true)
            case .blank:
                endParagraph(para(F * lh * 0.6), own: true)
            case .head:
                let size = L(0.45), title = (k.title ?? "").uppercased()
                sections.append(ScriptSection(title: k.title ?? "", char: out.length, source: off))
                heads += 1
                let style = para(size * 1.3, before: size * 1.1, after: size * 0.3)
                append(title, [.font: Self.font(size, .bold), .foregroundColor: Self.sectionOrange, .kern: size * 0.08,
                               .paragraphStyle: style, .tpOwnRow: true, .tpRule: true])
                endParagraph(style, own: true)
            case .who:
                let size = L(0.4), name = k.name ?? ""
                speakers.insert(name.lowercased())
                let style = para(size * 2.2, before: F * 0.2)
                tag((name + (k.aside.map { " · " + $0 } ?? "")).uppercased(), size: size, weight: .heavy, colour: colourOf(name),
                    style: style, own: true, baseline: 0)
                endParagraph(style, own: true)
            case .dir, .note:
                if k.kind == .dir { dirs += 1 } else { notes += 1 }
                guard settings.showDirections else { break }
                let isNote = k.kind == .note
                let size = L(isNote ? 0.45 : 0.5), colour = isNote ? Self.noteYellow : Self.directionBlue
                let style = para(size * 1.4, before: size * 0.35, after: size * 0.35)
                if let label = k.label, !label.isEmpty {
                    tag(label.uppercased(), size: size * 0.8, weight: .bold, colour: colour, fill: colour.withAlphaComponent(0.16),
                        style: style, own: true, baseline: 0)
                }
                var a: [NSAttributedString.Key: Any] = [.font: Self.font(size, .regular, italic: !isNote), .foregroundColor: colour,
                                                        .paragraphStyle: style, .tpOwnRow: true]
                if isNote { a[.tpNote] = true }
                append(k.body ?? line.trimmingCharacters(in: .whitespaces), a)
                endParagraph(style, own: true)
            case .say:
                var body = line, at = off
                if k.time != nil || k.who != nil {   // a timing and/or speaker at the start: tags, then the words
                    var rest = line.trimmingCharacters(in: .whitespaces)
                    if let time = k.time {
                        if settings.showDirections {
                            tag(time, size: L(0.38), weight: .semibold, colour: UIColor(white: 0.67, alpha: 1), mono: true,
                                style: sayStyle, own: false, baseline: lift + F * 0.12)
                        }
                        rest = ScriptSorter.timecode.stringByReplacingMatches(in: rest, range: NSRange(rest.startIndex..., in: rest), withTemplate: "")
                    }
                    if let who = k.who {
                        speakers.insert(who.lowercased())
                        tag((who + (k.aside.map { " · " + $0 } ?? "")).uppercased(), size: L(0.4), weight: .heavy, colour: colourOf(who),
                            style: sayStyle, own: false, baseline: lift + F * 0.1)
                        if let colon = rest.firstIndex(of: ":") { rest = String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces) }
                    }
                    at = off + (line as NSString).length - (rest as NSString).length
                    body = rest
                }
                renderWords(body, at: at)
                endParagraph(sayStyle, own: false)
            }
        }

        if out.length == 0 { append("Nothing to show yet.", [.font: Self.font(F), .foregroundColor: ink, .paragraphStyle: sayStyle]) }
        text = out; self.words = words; self.sections = sections; hasModes = ScriptSorter.hasModes(kinds)
        var bits: [String] = []
        func count(_ n: Int, _ one: String, _ many: String) { if n > 0 { bits.append("\(n) \(n == 1 ? one : many)") } }
        count(heads, "heading", "headings"); count(speakers.count, "speaker", "speakers")
        count(dirs, "direction", "directions"); count(notes, "note", "notes")
        if modes > 0 { bits.append("camera and voiceover parts") }
        summary = bits.isEmpty ? "" : "Found " + bits.joined(separator: ", ")
    }
}
