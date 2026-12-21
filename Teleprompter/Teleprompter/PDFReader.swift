import Foundation
import PDFKit
#if canImport(UIKit)
import UIKit
private typealias PDFFont = UIFont
#else
import AppKit
private typealias PDFFont = NSFont
#endif

/// Turns a PDF back into a script. A PDF only knows where each line of text sits on the page, so this
/// rebuilds the paragraphs from that: lines close together in the same size of text are one paragraph,
/// bigger text is a heading, page numbers are dropped and sentences carry on across page breaks.
enum PDFReader {
    private struct Line {
        var text: String
        var size: CGFloat
        var minX: CGFloat, maxX: CGFloat, minY: CGFloat
        var page: Int
        var bold: Bool
    }

    /// nil if the PDF gives no layout to work from (the caller then falls back to plain text).
    static func script(from doc: PDFDocument) -> String? {
        var lines: [Line] = []
        for p in 0..<doc.pageCount {
            guard let page = doc.page(at: p), let a = page.attributedString else { continue }
            let s = a.string as NSString
            var loc = 0
            while loc < s.length {
                let r = s.lineRange(for: NSRange(location: loc, length: 0))
                loc = NSMaxRange(r)
                var body = r
                while body.length > 0, let c = Unicode.Scalar(s.character(at: NSMaxRange(body) - 1)),
                      CharacterSet.newlines.contains(c) { body.length -= 1 }
                let raw = s.substring(with: body)
                guard !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                let box = page.selection(for: body)?.bounds(for: page) ?? .zero
                // Size: the biggest text on the line; inline bold becomes **bold** unless the whole line is bold
                var size: CGFloat = 0, text = "", allBold = true, anyText = false
                a.enumerateAttribute(.font, in: body) { value, range, _ in
                    let f = value as? PDFFont
                    let piece = (a.string as NSString).substring(with: range)
                    size = max(size, f?.pointSize ?? 0)
                    let bold = f.map(isBold) ?? false
                    if !piece.trimmingCharacters(in: .whitespaces).isEmpty { anyText = true; if !bold { allBold = false } }
                    text += bold ? "\u{1}" + piece + "\u{2}" : piece
                }
                if !anyText { allBold = false }
                text = allBold ? text.replacingOccurrences(of: "\u{1}", with: "").replacingOccurrences(of: "\u{2}", with: "")
                               : markBold(text)
                lines.append(Line(text: text.trimmingCharacters(in: .whitespaces), size: size, minX: box.minX, maxX: box.maxX,
                                  minY: box.minY, page: p, bold: allBold))
            }
        }
        guard !lines.isEmpty, lines.contains(where: { $0.size > 0 }) else { return nil }

        // The size most of the text is in
        var weight: [CGFloat: Int] = [:]
        for l in lines { weight[(l.size * 2).rounded() / 2, default: 0] += l.text.count }
        let body = weight.max { $0.value < $1.value }?.key ?? 12

        // Page numbers and running footers
        let pageNumber = try! NSRegularExpression(pattern: "^(page\\s*)?\\d{1,4}(\\s*(/|of)\\s*\\d{1,4})?$", options: .caseInsensitive)
        lines.removeAll { l in
            pageNumber.firstMatch(in: l.text, range: NSRange(l.text.startIndex..., in: l.text)) != nil
        }
        guard !lines.isEmpty else { return nil }
        let left = lines.filter { abs($0.size - body) < 0.6 }.map(\.minX).min() ?? 0
        let right = lines.filter { abs($0.size - body) < 0.6 }.map(\.maxX).max() ?? 0

        var out: [String] = []
        var para = "", prev: Line?
        func flush() { if !para.isEmpty { out.append(para) }; para = "" }
        for l in lines {
            let heading = l.size >= body * 1.08
            if let p = prev {
                let sameSize = abs(p.size - l.size) < 0.6
                let pitch = p.minY - l.minY                       // PDF y counts up the page
                let fullLine = p.maxX >= right - l.size * 4       // the line before ran to the margin: it wrapped
                let flush1 = abs(l.minX - left) < l.size * 1.5 || abs(l.minX - p.minX) < l.size
                let wraps = sameSize && !heading && !p.bold && !l.bold && fullLine && flush1 &&
                    (p.page == l.page ? pitch > 0 && pitch < l.size * 1.75
                                      : !(p.text.last.map { ".!?:".contains($0) } ?? true))   // across a page break
                if wraps {
                    if para.hasSuffix("-"), let c = l.text.first, c.isLowercase { para.removeLast(); para += l.text }
                    else { para += " " + l.text }
                    prev = l
                    continue
                }
                flush()
                // A gap the size of a blank line (or a new page) between paragraphs keeps them apart
                let gap = p.page != l.page || pitch > max(p.size, l.size) * 1.85
                if gap || heading { out.append("") }
            }
            para = heading ? "# " + l.text : l.text
            prev = l
        }
        flush()
        return out.joined(separator: "\n")
    }

    private static func isBold(_ f: PDFFont) -> Bool {
        let n = f.fontName.lowercased()
        return ["bold", "semibold", "demibold", "heavy", "black"].contains { n.contains($0) }
    }

    /// Turns the bold markers into **…**, round whole words.
    private static func markBold(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\u{2}\u{1}", with: "")
        t = t.replacingOccurrences(of: "\u{1}(\\s*)", with: "$1**", options: .regularExpression)
        t = t.replacingOccurrences(of: "(\\s*)\u{2}", with: "**$1", options: .regularExpression)
        return t.replacingOccurrences(of: "\\*\\*\\*\\*", with: "", options: .regularExpression)
    }
}
