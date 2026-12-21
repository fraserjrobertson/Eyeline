import Compression
import PDFKit
import UIKit

/// Reads a script out of a text, Markdown, RTF, Word (.docx) or PDF file. Bold, italic and
/// underline become the prompter's own marks (**bold**, *italic*, __underline__), and Word
/// headings become # headings, so they show the same way.
enum ScriptImport {
    struct Failure: LocalizedError { let errorDescription: String? }

    static func text(from url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        if ext == "doc" || ext == "pages" { throw Failure(errorDescription: "Save it as .docx or PDF first, then open that.") }
        let data = try Data(contentsOf: url)
        var t: String
        switch ext {
        case "docx": t = try docx(data)
        case "rtf", "rtfd": t = try rtf(data)
        case "pdf": t = try pdf(data)
        default: t = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        }
        t = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        t = t.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { throw Failure(errorDescription: "No text found in that file.") }
        return t
    }

    // MARK: PDF

    private static func pdf(_ data: Data) throws -> String {
        guard let doc = PDFDocument(data: data) else { throw Failure(errorDescription: "Couldn’t read that PDF.") }
        let raw = doc.string ?? ""
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Failure(errorDescription: "That PDF has no selectable text (it may be a scan).")
        }
        // Rebuild paragraphs and headings from where the text sits on the page
        if let script = PDFReader.script(from: doc), !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return script }
        // No layout to go on: PDF text has a hard break at the end of every line, so rejoin lines unless one ends a sentence.
        return raw.replacingOccurrences(of: "([^.!?:”\"\\n])\\n(?!\\n)", with: "$1 ", options: .regularExpression)
    }

    // MARK: RTF

    private static func rtf(_ data: Data) throws -> String {
        guard let a = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                              documentAttributes: nil) else {
            throw Failure(errorDescription: "Couldn’t read that RTF file.")
        }
        var out = ""
        a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, range, _ in
            let piece = (a.string as NSString).substring(with: range)
            let traits = (attrs[.font] as? UIFont)?.fontDescriptor.symbolicTraits ?? []
            let underline = (attrs[.underlineStyle] as? Int ?? 0) != 0
            out += marked(piece, bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic), underline: underline)
        }
        return out
    }

    /// Wraps the words of `t` in formatting marks, line by line, leaving the spaces round them outside.
    private static func marked(_ t: String, bold: Bool, italic: Bool, underline: Bool) -> String {
        guard bold || italic || underline else { return t }
        return t.components(separatedBy: "\n").map { line in
            let core = line.trimmingCharacters(in: .whitespaces)
            guard !core.isEmpty, let r = line.range(of: core) else { return line }
            var m = core
            if underline { m = "__" + m + "__" }
            if italic { m = "*" + m + "*" }
            if bold { m = "**" + m + "**" }
            return line.replacingCharacters(in: r, with: m)
        }.joined(separator: "\n")
    }

    // MARK: Word

    private static func docx(_ data: Data) throws -> String {
        let xml = try unzip(data, entry: "word/document.xml")
        let reader = DocxReader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        guard parser.parse() else { throw Failure(errorDescription: "Couldn’t read that Word file.") }
        return reader.paragraphs.joined(separator: "\n")
    }

    /// Reads one file out of a zip (a .docx is a zip of XML files).
    private static func unzip(_ zip: Data, entry name: String) throws -> Data {
        let bytes = [UInt8](zip)
        func u16(_ o: Int) -> Int { o + 1 < bytes.count ? Int(bytes[o]) | Int(bytes[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { o + 3 < bytes.count ? u16(o) | u16(o + 2) << 16 : 0 }
        let notWord = Failure(errorDescription: "That doesn’t look like a Word file.")
        var end = bytes.count - 22
        while end >= 0 && u32(end) != 0x06054b50 { end -= 1 }
        guard end >= 0 else { throw notWord }
        var p = u32(end + 16)
        for _ in 0..<u16(end + 10) {
            guard u32(p) == 0x02014b50 else { break }
            let method = u16(p + 10), packed = u32(p + 20), size = u32(p + 24)
            let nameLen = u16(p + 28), extraLen = u16(p + 30), commentLen = u16(p + 32), local = u32(p + 42)
            let entryName = String(decoding: bytes[(p + 46)..<min(bytes.count, p + 46 + nameLen)], as: UTF8.self)
            if entryName == name {
                let start = local + 30 + u16(local + 26) + u16(local + 28)
                guard start + packed <= bytes.count else { throw notWord }
                let stored = Data(bytes[start..<(start + packed)])
                if method == 0 { return stored }
                var out = Data(count: max(size, 1))
                let written = out.withUnsafeMutableBytes { dst in
                    stored.withUnsafeBytes { src in
                        compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                                  src.bindMemory(to: UInt8.self).baseAddress!, packed, nil, COMPRESSION_ZLIB)
                    }
                }
                guard written > 0 else { throw notWord }
                return out.prefix(written)
            }
            p += 46 + nameLen + extraLen + commentLen
        }
        throw Failure(errorDescription: "No text found in that Word file.")
    }

    /// Collects each paragraph's text from Word's XML, merging runs with the same formatting.
    private final class DocxReader: NSObject, XMLParserDelegate {
        var paragraphs: [String] = []
        private var runs: [(text: String, b: Bool, i: Bool, u: Bool)] = []
        private var style = ""
        private var inText = false, inRunProps = false
        private var run = "", b = false, i = false, u = false

        private func on(_ attrs: [String: String]) -> Bool { !["0", "false", "none"].contains(attrs["w:val"] ?? "") }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes attrs: [String: String] = [:]) {
            switch name {
            case "w:p": runs = []; style = ""
            case "w:r": run = ""; b = false; i = false; u = false
            case "w:rPr": inRunProps = true
            case "w:b" where inRunProps: b = on(attrs)
            case "w:i" where inRunProps: i = on(attrs)
            case "w:u" where inRunProps: u = on(attrs)
            case "w:t": inText = true
            case "w:tab": run += " "
            case "w:br": run += "\n"
            case "w:pStyle": style = attrs["w:val"] ?? ""
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { if inText { run += string } }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "w:t": inText = false
            case "w:rPr": inRunProps = false
            case "w:r":
                guard !run.isEmpty else { break }
                if let last = runs.last, last.b == b, last.i == i, last.u == u { runs[runs.count - 1].text += run }
                else { runs.append((run, b, i, u)) }
            case "w:p":
                if style.lowercased().hasPrefix("heading") || style.lowercased().hasPrefix("title") {
                    let title = runs.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty { paragraphs.append("# " + title); break }
                }
                paragraphs.append(runs.map { ScriptImport.marked($0.text, bold: $0.b, italic: $0.i, underline: $0.u) }.joined())
            default: break
            }
        }
    }
}
