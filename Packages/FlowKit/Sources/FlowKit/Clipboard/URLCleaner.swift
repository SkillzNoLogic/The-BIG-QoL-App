import AppKit

/// One entry of the editable list: which query parameters to drop on which sites.
struct URLRule: Codable, Identifiable, Equatable, Sendable {
    enum Rewrite: String, Codable, Sendable { case amazonProduct }
    var id = UUID()
    var name: String
    /// Empty means every site. "example.com" also covers its subdomains; "google.*" covers google.de, www.google.co.uk and so on.
    var hosts: [String] = []
    /// Parameter names, compared case-insensitively. A trailing "*" matches by prefix ("utm_*").
    var params: [String] = []
    /// A path rewrite that goes with the rule, such as Amazon's long product paths → /dp/ID.
    var rewrite: Rewrite?
    var enabled = true

    func applies(to host: String) -> Bool { hosts.isEmpty || hosts.contains { URLCleaner.host(host, matches: $0) } }
    func drops(_ param: String) -> Bool {
        let p = param.lowercased()
        return params.contains { r in
            let r = r.trimmingCharacters(in: .whitespaces).lowercased()
            if r.hasSuffix("*") { let base = r.dropLast(); return !base.isEmpty && p.hasPrefix(base) }
            return !r.isEmpty && p == r
        }
    }
}

/// Removes tracking parameters from links. Works on the text only: never follows a link and never contacts a server,
/// so shortened links (bit.ly, t.co…) stay as they are.
enum URLCleaner {
    static let defaultRules: [URLRule] = [
        URLRule(name: "Common trackers (all sites)", params: ["utm_*", "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "mc_eid", "mc_cid", "igshid", "igsh", "yclid", "twclid", "ttclid",
                                                             "li_fat_id", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "hsctatracking", "mkt_tok", "oly_anon_id", "oly_enc_id", "vero_id", "vero_conv", "_openstat", "wickedid", "rb_clickid", "srsltid", "_branch_match_id", "_branch_referrer"]),
        URLRule(name: "YouTube", hosts: ["youtube.com", "youtu.be", "youtube-nocookie.com"], params: ["si", "feature", "pp", "ab_channel"]),
        URLRule(name: "Spotify", hosts: ["spotify.com", "spotify.link"], params: ["si", "nd", "dl_branch", "context"]),
        URLRule(name: "X / Twitter", hosts: ["twitter.com", "x.com"], params: ["s", "t", "ref_src", "ref_url"]),
        URLRule(name: "Instagram and Threads", hosts: ["instagram.com", "threads.net", "threads.com"], params: ["img_index", "ig_rid"]),
        URLRule(name: "Facebook", hosts: ["facebook.com", "fb.watch"], params: ["mibextid", "rdid", "sfnsn", "ref", "__tn__", "__cft__*"]),
        URLRule(name: "TikTok", hosts: ["tiktok.com"], params: ["_r", "_t", "is_from_webapp", "sender_device", "sender_web_id", "is_copy_url", "share_app_id", "share_link_id", "share_item_id", "u_code", "preview_pb", "social_share_type", "timestamp", "user_id", "tt_from"]),
        URLRule(name: "LinkedIn", hosts: ["linkedin.com"], params: ["trk", "trkinfo", "trackingid", "refid", "lipi", "midtoken", "midsig", "eid", "otptoken", "rcm"]),
        URLRule(name: "Reddit", hosts: ["reddit.com"], params: ["share_id", "ref", "ref_source", "rdt", "correlation_id", "post_fullname"]),
        URLRule(name: "Amazon", hosts: ["amazon.*", "amzn.*"], params: ["ref", "ref_", "pf_rd_*", "pd_rd_*", "qid", "sr", "crid", "sprefix", "dib", "dib_tag", "content-id", "tag", "linkcode", "linkid", "camp", "creative", "creativeasin", "ascsubtag", "smid", "spia", "psc", "th", "_encoding", "social_share"], rewrite: .amazonProduct),
        URLRule(name: "Google Search", hosts: ["google.*"], params: ["ved", "ei", "sca_esv", "sca_upv", "gs_lcp", "gs_lcrp", "gs_lp", "sclient", "oq", "aqs", "sourceid", "uact", "bih", "biw", "rlz", "sxsrf", "iflsig", "client", "ie"]),
        URLRule(name: "Bing", hosts: ["bing.com"], params: ["form", "cvid", "qs", "sp", "sc", "sk", "pq", "ghsh", "ghacc", "ghpl"]),
        URLRule(name: "eBay", hosts: ["ebay.*"], params: ["_trkparms", "_trksid", "hash", "amdata", "mkevt", "mkcid", "mkrid", "campid", "toolid", "customid", "var", "_from"]),
        URLRule(name: "AliExpress", hosts: ["aliexpress.com", "aliexpress.us"], params: ["spm", "scm", "algo_pvid", "algo_exp_id", "pdp_ext_f", "pdp_npi", "gatewayadapt", "aff_*", "sk", "terminal_id", "pvid", "utparam-url"]),
        URLRule(name: "Medium", hosts: ["medium.com"], params: ["source", "sk"]),
    ]

    /// Host patterns: "example.com" (and subdomains) or "name.*" (any public suffix of up to two short labels).
    static func host(_ host: String, matches pattern: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")), p = pattern.lowercased().trimmed
        guard !p.isEmpty else { return false }
        if p.hasSuffix(".*") {
            let base = p.dropLast(2).split(separator: "."), labels = h.split(separator: ".")
            guard !base.isEmpty, labels.count > base.count else { return false }
            for i in 0...(labels.count - base.count) where Array(labels[i..<(i + base.count)]) == base {
                let rest = labels[(i + base.count)...]
                if (1...2).contains(rest.count), rest.allSatisfy({ (2...3).contains($0.count) && $0.allSatisfy(\.isLetter) }) { return true }
            }
            return false
        }
        return h == p || h.hasSuffix("." + p)
    }

    /// A single web address and nothing else (surrounding whitespace allowed).
    static func singleURL(_ s: String) -> String? {
        let t = s.trimmed
        guard !t.isEmpty, t.utf8.count <= 8000, !t.contains(where: \.isWhitespace),
              let c = URLComponents(string: t), let sc = c.scheme?.lowercased(), ["http", "https"].contains(sc), let h = c.host, h.contains(".") else { return nil }
        return t
    }

    /// The cleaned address, or the input unchanged (byte for byte) when nothing applies. Only http(s) links are touched.
    struct Options: Equatable, Sendable {
        /// Drops "#…" too. Off by default: some sites keep their state there.
        var stripFragment = false
        /// Turns http:// into https://.
        var upgradeHTTPS = false
    }
    static func clean(_ s: String, rules: [URLRule] = defaultRules, options o: Options = .init()) -> String {
        guard var c = URLComponents(string: s), let sc = c.scheme?.lowercased(), ["http", "https"].contains(sc), let host = c.host?.lowercased(), !host.isEmpty else { return s }
        let active = rules.filter { $0.enabled && $0.applies(to: host) }
        guard !active.isEmpty || o != Options() else { return s }
        var changed = false
        if o.upgradeHTTPS, sc == "http" { c.scheme = "https"; changed = true }
        if o.stripFragment, c.percentEncodedFragment != nil { c.percentEncodedFragment = nil; changed = true }
        if active.contains(where: { $0.rewrite == .amazonProduct }), let id = amazonProductID(c.percentEncodedPath) {
            let path = "/dp/" + id
            if c.percentEncodedPath != path || c.percentEncodedQuery != nil || c.percentEncodedFragment != nil {
                c.percentEncodedPath = path; c.percentEncodedQuery = nil; c.percentEncodedFragment = nil; changed = true
            }
        }
        if let q = c.percentEncodedQuery, !q.isEmpty {
            // Split by hand so that every kept parameter keeps its exact spelling and encoding.
            let parts = q.split(separator: "&", omittingEmptySubsequences: false)
            let kept = parts.filter { p in
                let name = String(p.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                let decoded = name.removingPercentEncoding ?? name
                return !active.contains { $0.drops(decoded) }
            }
            if kept.count != parts.count {
                changed = true
                let k = kept.filter { !$0.isEmpty }
                c.percentEncodedQuery = k.isEmpty ? nil : k.joined(separator: "&")
            }
        }
        guard changed, let out = c.string else { return s }
        return out
    }

    /// The ten-character product number in an Amazon path: /Some-Name/dp/B0ABCDEF12/ref=…, /gp/product/…, /gp/aw/d/…
    static func amazonProductID(_ path: String) -> String? {
        let segs = path.split(separator: "/").map(String.init)
        for (i, s) in segs.enumerated() {
            let next: String?
            switch s.lowercased() {
            case "dp", "d": next = segs.indices.contains(i + 1) ? segs[i + 1] : nil
            case "product" where i > 0 && segs[i - 1].lowercased() == "gp": next = segs.indices.contains(i + 1) ? segs[i + 1] : nil
            default: next = nil
            }
            if let n = next, n.count == 10, n.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) { return n }
        }
        return nil
    }

    /// Cleans every link inside a piece of text. Trailing punctuation is not part of a link.
    static func cleanText(_ text: String, rules: [URLRule] = defaultRules, options: Options = .init()) -> (text: String, count: Int) {
        var out = "", count = 0, rest = Substring(text)
        while let r = rest.range(of: #"https?://[^\s<>"'`]+"#, options: [.regularExpression, .caseInsensitive]) {
            out += rest[..<r.lowerBound]
            var link = rest[r]
            var tail = Substring("")
            while let last = link.last, ".,;:!?)]}'\"".contains(last) {
                // Keep a closing bracket that belongs to the link, as in Wikipedia's …_(disambiguation).
                if last == ")", link.filter({ $0 == "(" }).count >= link.filter({ $0 == ")" }).count { break }
                tail = String(last) + tail; link = link.dropLast()
            }
            let c = clean(String(link), rules: rules, options: options)
            if c != String(link) { count += 1 }
            out += c + tail
            rest = rest[r.upperBound...]
        }
        return (out + rest, count)
    }
}

/// Rewrites the URL inside a copied pasteboard item and leaves every other representation alone.
enum URLPasteboard {
    typealias Item = [String: Data]
    /// Types a single copied link may carry. Anything else (rich text, HTML, images, files) means it is more than a link.
    static let linkTypes: Set<String> = [NSPasteboard.PasteboardType.string.rawValue, NSPasteboard.PasteboardType.URL.rawValue, "public.url-name", "public.utf16-external-plain-text", "public.utf16-plain-text",
                                         "Apple URL pasteboard type", "CorePasteboardFlavorType 0x75726C20", "CorePasteboardFlavorType 0x75726C6E", "WebURLsWithTitlesPboardType", "NSStringPboardType",
                                         "org.chromium.source-url", "com.apple.webarchive.url", "org.nspasteboard.source", "com.apple.linkpresentation.metadata", "com.apple.is-remote-clipboard"]
    static let marker = "com.skillznologic.bigqol.clean-url"
    static let privateTypes: Set<String> = [NSPasteboard.PasteboardType.transient.rawValue, NSPasteboard.PasteboardType.concealed.rawValue, NSPasteboard.PasteboardType.autoGenerated.rawValue, "com.agilebits.onepassword"]

    /// Replaces the link in every representation that holds it as text or inside a property list.
    static func rewrite(_ items: [Item], from old: String, to new: String) -> [Item] {
        items.map { item in
            var out = item
            for (t, d) in item {
                if let s = String(data: d, encoding: .utf8), s.trimmed == old { out[t] = Data(s.replacingOccurrences(of: old, with: new).utf8) }
                else if t.contains("utf16"), let s = String(data: d, encoding: .utf16LittleEndian) ?? String(data: d, encoding: .utf16), s.trimmed == old { out[t] = s.replacingOccurrences(of: old, with: new).data(using: .utf16LittleEndian) }
                else if let p = try? PropertyListSerialization.propertyList(from: d, format: nil), case let r = replace(p, old, new), r.1,
                        let nd = try? PropertyListSerialization.data(fromPropertyList: r.0, format: .binary, options: 0) { out[t] = nd }
            }
            out[marker] = Data()
            return out
        }
    }
    private static func replace(_ v: Any, _ old: String, _ new: String) -> (Any, Bool) {
        if let s = v as? String { return s.trimmed == old ? (new, true) : (s, false) }
        if let a = v as? [Any] { var hit = false; let m = a.map { let r = replace($0, old, new); hit = hit || r.1; return r.0 }; return (m, hit) }
        if let d = v as? [String: Any] { var hit = false; var m: [String: Any] = [:]; for (k, x) in d { let r = replace(x, old, new); hit = hit || r.1; m[k] = r.0 }; return (m, hit) }
        return (v, false)
    }
}

/// When automatic cleaning acts. Pure, so that the guard against reacting to our own writes can be tested.
struct AutoCleanGuard: Equatable {
    enum Decision: Equatable { case skip(Reason), clean(from: String, to: String) }
    enum Reason: Equatable { case unchanged, ownWrite, marked, privateData, notSingleItem, notOnlyALink, notAURL, alreadyClean, busy }
    /// Change count right after our last write.
    private(set) var lastWrite: Int?
    private(set) var seen: Int?

    /// Only what is copied from now on is cleaned, not what was on the clipboard already.
    mutating func begin(changeCount: Int) { seen = changeCount; lastWrite = nil }
    mutating func wrote(changeCount: Int) { lastWrite = changeCount }

    mutating func decide(changeCount: Int, itemCount: Int, types: [String], text: String?, rules: [URLRule], options: URLCleaner.Options = .init(), busy: Bool = false) -> Decision {
        guard changeCount != seen else { return .skip(.unchanged) }
        seen = changeCount
        if changeCount == lastWrite { return .skip(.ownWrite) }
        let t = Set(types)
        if t.contains(URLPasteboard.marker) { return .skip(.marked) }
        if busy { return .skip(.busy) }
        if !t.isDisjoint(with: URLPasteboard.privateTypes) { return .skip(.privateData) }
        guard itemCount == 1 else { return .skip(.notSingleItem) }
        guard t.isSubset(of: URLPasteboard.linkTypes) else { return .skip(.notOnlyALink) }
        guard let text, let url = URLCleaner.singleURL(text) else { return .skip(.notAURL) }
        let c = URLCleaner.clean(url, rules: rules, options: options)
        return c == url ? .skip(.alreadyClean) : .clean(from: url, to: c)
    }
}
