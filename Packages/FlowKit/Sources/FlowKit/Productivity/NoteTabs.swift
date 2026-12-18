import AppKit
import CoreText
import QoLCore

/// The open tabs of the notes window: file names inside the notes folder, in order. Saved between launches.
struct NoteTabs: Codable, Equatable {
    var files: [String] = []
    var active: String?

    /// Opens a tab next to the active one, or selects it when it is open already.
    mutating func open(_ f: String) {
        if !files.contains(f) {
            if let a = active, let i = files.firstIndex(of: a) { files.insert(f, at: i + 1) } else { files.append(f) }
        }
        active = f
    }
    /// Closes a tab. When it was the active one, its right neighbour (or the new last tab) becomes active.
    mutating func close(_ f: String) {
        guard let i = files.firstIndex(of: f) else { return }
        files.remove(at: i)
        if active == f { active = files.isEmpty ? nil : files[min(i, files.count - 1)] }
    }
    mutating func rename(_ old: String, to new: String) {
        if let i = files.firstIndex(of: old) { if files.contains(new) { files.remove(at: i) } else { files[i] = new } }
        if active == old { active = new }
    }
    /// Forgets tabs whose file is gone (deleted or renamed by another app).
    mutating func prune(existing: (String) -> Bool) {
        let before = files
        files = files.filter(existing)
        if let a = active, !files.contains(a) {
            let i = before.firstIndex(of: a) ?? 0
            active = before[i...].dropFirst().first(where: files.contains) ?? files.last
        }
    }
    mutating func move(_ f: String, by offset: Int) {
        guard let i = files.firstIndex(of: f) else { return }
        let j = max(0, min(files.count - 1, i + offset))
        files.remove(at: i); files.insert(f, at: j)
    }
    /// ⌃Tab order, wrapping around.
    func neighbour(of f: String?, _ step: Int) -> String? {
        guard !files.isEmpty else { return nil }
        guard let f, let i = files.firstIndex(of: f) else { return files.first }
        return files[((i + step) % files.count + files.count) % files.count]
    }
}

/// Saves a note as Markdown, plain text or PDF. Nothing here touches AppKit views, so it runs off the main thread.
enum NoteExport {
    enum Format: String, CaseIterable, Identifiable {
        case markdown = "md", text = "txt", pdf = "pdf"
        var id: String { rawValue }
        var title: String { switch self { case .markdown: "Markdown"; case .text: "Plain Text"; case .pdf: "PDF" } }
    }

    static func data(_ md: String, as f: Format, title: String) throws -> Data {
        switch f {
        case .markdown: return Data(md.utf8)
        case .text: return Data(plainText(md).utf8)
        case .pdf: return try pdf(md, title: title)
        }
    }
    static func write(_ md: String, as f: Format, title: String, to url: URL) throws {
        let d = try data(md, as: f, title: title)
        do { try d.write(to: url, options: .atomic) } catch { throw FeatureError("Could not save \(url.lastPathComponent): \(error.localizedDescription)") }
    }

    // MARK: plain text

    static func inlinePlain(_ s: String) -> String {
        var t = s
        func sub(_ re: String, _ w: String) { t = t.replacingOccurrences(of: re, with: w, options: .regularExpression) }
        sub(#"!\[([^\]]*)\]\(([^)\s]+)\)"#, "$1")
        sub(#"\[([^\]]+)\]\(([^)\s]+)\)"#, "$1 ($2)")
        sub(#"`([^`]+)`"#, "$1")
        sub(#"(\*\*|__)(.+?)\1"#, "$2")
        sub(#"(?<![*\w])\*([^*\s][^*]*)\*(?![*\w])"#, "$1")
        sub(#"(?<![_\w])_([^_\s][^_]*)_(?![_\w])"#, "$1")
        sub(#"~~(.+?)~~"#, "$1")
        return t
    }
    /// Markdown without its markup: headings, emphasis, code fences and link syntax go; list bullets become •.
    static func plainText(_ md: String) -> String {
        var out: [String] = [], code = false
        for line in md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.toggle(); continue }
            if code { out.append(line); continue }
            out.append(blockPlain(line).text)
        }
        return out.joined(separator: "\n")
    }

    enum Block: Equatable { case heading(Int), bullet(Int), numbered, quote, rule, paragraph }
    /// One line of Markdown: what kind of block it is and its text without markup.
    static func blockPlain(_ line: String) -> (block: Block, text: String) {
        if let m = line.firstMatch(of: /^(#{1,6})\s+(.*?)\s*#*\s*$/) { return (.heading(m.1.count), inlinePlain(String(m.2))) }
        if line.firstMatch(of: /^\s*([-*_])(\s*\1){2,}\s*$/) != nil { return (.rule, "") }
        if let m = line.firstMatch(of: /^(\s*)[-*+]\s+(?:\[( |x|X)\]\s+)?(.*)$/) {
            let box = m.2.map { $0 == " " ? "☐ " : "☑ " } ?? ""
            return (.bullet(m.1.count / 2), String(repeating: "  ", count: m.1.count / 2) + "• " + box + inlinePlain(String(m.3)))
        }
        if let m = line.firstMatch(of: /^\s*(\d+[.)])\s+(.*)$/) { return (.numbered, "\(m.1) " + inlinePlain(String(m.2))) }
        if let m = line.firstMatch(of: /^\s*>\s?(.*)$/) { return (.quote, inlinePlain(String(m.1))) }
        return (.paragraph, inlinePlain(line))
    }

    // MARK: PDF

    /// A4 pages with the note laid out by Core Text: headings, lists, quotes and code blocks keep their look.
    static func pdf(_ md: String, title: String, page: CGSize = CGSize(width: 595, height: 842), margin: CGFloat = 56) throws -> Data {
        let text = attributed(md)
        let out = NSMutableData()
        var box = CGRect(origin: .zero, size: page)
        guard let consumer = CGDataConsumer(data: out as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: title, kCGPDFContextCreator: "BigQoL"] as CFDictionary) else { throw FeatureError("Could not create the PDF") }
        let setter = CTFramesetterCreateWithAttributedString(text)
        let frameRect = CGRect(x: margin, y: margin, width: page.width - 2 * margin, height: page.height - 2 * margin)
        var start = 0, pages = 0
        repeat {
            ctx.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: start, length: 0), CGPath(rect: frameRect, transform: nil), nil)
            CTFrameDraw(frame, ctx)
            ctx.endPDFPage()
            let r = CTFrameGetVisibleStringRange(frame)
            pages += 1
            guard r.length > 0 else { break }
            start += r.length
        } while start < text.length && pages < 5000
        ctx.closePDF()
        return out as Data
    }

    static func attributed(_ md: String) -> NSAttributedString {
        let s = NSMutableAttributedString()
        func font(_ size: CGFloat, bold: Bool = false, italic: Bool = false, mono: Bool = false) -> CTFont {
            let base = CTFontCreateUIFontForLanguage(mono ? .userFixedPitch : .system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            var traits: CTFontSymbolicTraits = []
            if bold { traits.insert(.traitBold) }; if italic { traits.insert(.traitItalic) }
            return traits.isEmpty ? base : (CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base)
        }
        func para(indent: CGFloat = 0, before: CGFloat = 0, after: CGFloat = 4) -> CTParagraphStyle {
            var i = indent, b = before, a = after
            return withUnsafeBytes(of: &i) { ib in withUnsafeBytes(of: &b) { bb in withUnsafeBytes(of: &a) { ab in
                let settings = [CTParagraphStyleSetting(spec: .headIndent, valueSize: MemoryLayout<CGFloat>.size, value: ib.baseAddress!),
                                CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: ib.baseAddress!),
                                CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: MemoryLayout<CGFloat>.size, value: bb.baseAddress!),
                                CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: ab.baseAddress!)]
                return CTParagraphStyleCreate(settings, settings.count)
            } } }
        }
        func add(_ t: String, _ f: CTFont, _ p: CTParagraphStyle) {
            s.append(NSAttributedString(string: t + "\n", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): f, NSAttributedString.Key(kCTParagraphStyleAttributeName as String): p]))
        }
        var code = false
        let body = font(11), mono = font(9.5, mono: true)
        for line in md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.toggle(); continue }
            if code { add(line, mono, para(indent: 12, after: 0)); continue }
            let b = blockPlain(line)
            switch b.block {
            case .heading(let n): add(b.text, font([22, 17, 14, 12, 11, 11][n - 1], bold: true), para(before: n <= 2 ? 10 : 6, after: 4))
            case .bullet(let level): add(b.text.trimmingCharacters(in: .whitespaces), body, para(indent: 12 + CGFloat(level) * 14, after: 2))
            case .numbered: add(b.text, body, para(indent: 12, after: 2))
            case .quote: add(b.text, font(11, italic: true), para(indent: 18))
            case .rule: add("—", body, para(before: 4, after: 4))
            case .paragraph: add(b.text, body, para())
            }
        }
        return s
    }
}
