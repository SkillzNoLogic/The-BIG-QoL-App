import Foundation

/// Small Markdown ↔ HTML bridge for Apple Notes, which speaks only simple HTML.
enum MarkdownHTML {
    static func escape(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;") }
    private static func inline(_ s: String) -> String {
        var t = escape(s)
        func sub(_ re: String, _ w: String) { t = t.replacingOccurrences(of: re, with: w, options: .regularExpression) }
        sub("`([^`]+)`", "<tt>$1</tt>"); sub("\\*\\*([^*]+)\\*\\*", "<b>$1</b>"); sub("(?<![*\\w])\\*([^*\\s][^*]*)\\*(?![*\\w])", "<i>$1</i>"); sub("~~([^~]+)~~", "<strike>$1</strike>")
        sub("\\[([^\\]]+)\\]\\(((?:https?|mailto|obsidian):[^)\\s]+)\\)", "<a href=\"$2\">$1</a>")
        return t
    }
    static func html(_ md: String) -> String {
        var out = "", list: String?, code = false
        func closeList() { if let l = list { out += "</\(l)>"; list = nil } }
        for line in md.components(separatedBy: "\n") {
            if line.hasPrefix("```") { closeList(); out += code ? "</pre>" : "<pre>"; code.toggle(); continue }
            if code { out += escape(line) + "\n"; continue }
            if let m = line.firstMatch(of: /^(#{1,3}) +(.+)$/) { closeList(); out += "<h\(m.1.count)>\(inline(String(m.2)))</h\(m.1.count)>"; continue }
            if let m = line.firstMatch(of: /^\s*(?:[-*+]|(\d+)\.) +(.*)$/) {
                let want = m.1 == nil ? "ul" : "ol"
                if list != want { closeList(); out += "<\(want)>"; list = want }
                out += "<li>\(inline(String(m.2)))</li>"; continue
            }
            closeList()
            out += line.trimmed.isEmpty ? "<div><br></div>" : "<div>\(inline(line))</div>"
        }
        closeList(); if code { out += "</pre>" }
        return out
    }
    static func markdown(_ html: String) -> String {
        var t = html.replacingOccurrences(of: "\r", with: "")
        func sub(_ re: String, _ w: String) { t = t.replacingOccurrences(of: re, with: w, options: [.regularExpression, .caseInsensitive]) }
        sub("(?s)<(script|style|head)\\b.*?</\\1>", "")
        // Code blocks keep their line breaks and fences: markers stand in for them while the other newlines are dropped.
        while let r = t.range(of: "(?s)<pre\\b[^>]*>.*?</pre>", options: [.regularExpression, .caseInsensitive]) {
            var inner = String(t[r]).replacingOccurrences(of: "^<pre\\b[^>]*>", with: "", options: [.regularExpression, .caseInsensitive]).replacingOccurrences(of: "</pre>$", with: "", options: [.regularExpression, .caseInsensitive])
            if inner.hasSuffix("\n") { inner.removeLast() }
            t.replaceSubrange(r, with: "\u{3}" + inner.replacingOccurrences(of: "\n", with: "\u{2}") + "\u{4}")
        }
        sub("\\n+", "")
        // Number ordered lists before the tags go.
        while let r = t.range(of: "(?s)<ol\\b[^>]*>.*?</ol>", options: [.regularExpression, .caseInsensitive]) {
            var n = 0, inner = String(t[r])
            while let li = inner.range(of: "<li\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) { n += 1; inner.replaceSubrange(li, with: "\u{1}\(n). ") }
            inner = inner.replacingOccurrences(of: "</?ol\\b[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
            t.replaceSubrange(r, with: inner)
        }
        t = t.replacingOccurrences(of: "\u{1}", with: "")
        for i in 1...3 { sub("<h\(i)\\b[^>]*>(.*?)</h\(i)>", String(repeating: "#", count: i) + " $1\n") }
        sub("<li\\b[^>]*>", "- "); sub("</li>", "\n"); sub("</?(ul|ol)\\b[^>]*>", "")
        sub("<(b|strong)>(.+?)</\\1>", "**$2**"); sub("<(i|em)>(.+?)</\\1>", "*$2*"); sub("<tt>(.+?)</tt>", "`$1`"); sub("<(strike|s)>(.+?)</\\1>", "~~$2~~")
        sub("<a\\b[^>]*href=\"([^\"]+)\"[^>]*>(.*?)</a>", "[$2]($1)")
        t = t.replacingOccurrences(of: "\u{2}", with: "\n").replacingOccurrences(of: "\u{3}", with: "```\n").replacingOccurrences(of: "\u{4}", with: "\n```\n")
        sub("<div\\b[^>]*>\\s*<br\\s*/?>\\s*</div>", "\n"); sub("<br\\s*/?>", "\n"); sub("</(div|p|pre)>", "\n"); sub("<[^>]+>", "")
        for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] { t = t.replacingOccurrences(of: a, with: b) }
        return t.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }.joined(separator: "\n").trimmed
    }
}
