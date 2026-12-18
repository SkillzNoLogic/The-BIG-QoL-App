import XCTest
import AppKit
import PDFKit
import Carbon.HIToolbox
import QoLCore
@testable import FlowKit

final class CleanURLTests: XCTestCase {
    func testCleans() {
        let cases: [(String, String)] = [
            ("https://example.com/page?utm_source=news&utm_medium=email&id=5", "https://example.com/page?id=5"),
            ("https://example.com/?fbclid=abc", "https://example.com/"),
            ("https://shop.example.com/a?gclid=1&q=a%20b&mc_eid=2#top", "https://shop.example.com/a?q=a%20b#top"),
            ("https://example.com/?UTM_Source=x&a=1", "https://example.com/?a=1"),
            ("https://example.com/?utm%5Fsource=x&a=1", "https://example.com/?a=1"),
            ("https://example.com/p?msclkid=1&igshid=2", "https://example.com/p"),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=abc&t=42", "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42"),
            ("https://youtu.be/dQw4w9WgXcQ?si=xyz", "https://youtu.be/dQw4w9WgXcQ"),
            ("https://music.youtube.com/watch?v=a&feature=share", "https://music.youtube.com/watch?v=a"),
            ("https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC?si=123abc", "https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC"),
            ("https://www.instagram.com/p/XYZ/?igshid=abc", "https://www.instagram.com/p/XYZ/"),
            ("https://x.com/user/status/1?s=20&t=abc", "https://x.com/user/status/1"),
            ("https://www.linkedin.com/posts/x?trk=public&utm_campaign=y", "https://www.linkedin.com/posts/x"),
            ("https://www.amazon.com/Some-Product-Name/dp/B08N5WRWNW/ref=sr_1_3?crid=2X&keywords=foo&qid=1&sr=8-3", "https://www.amazon.com/dp/B08N5WRWNW"),
            ("https://www.amazon.co.uk/gp/product/B000000001?pf_rd_r=X&th=1", "https://www.amazon.co.uk/dp/B000000001"),
            ("https://www.amazon.de/s?k=tastatur&ref=nb_sb_noss&crid=1", "https://www.amazon.de/s?k=tastatur"),
            ("https://www.google.com/search?q=swift&ei=abc&ved=x&oq=swift", "https://www.google.com/search?q=swift"),
            ("https://www.google.co.uk/search?q=a&sxsrf=1", "https://www.google.co.uk/search?q=a"),
        ]
        for (dirty, clean) in cases { XCTAssertEqual(URLCleaner.clean(dirty), clean, dirty); XCTAssertEqual(URLCleaner.clean(clean), clean, "cleaning twice changes nothing: \(clean)") }
    }
    func testLeavesAlone() {
        for s in ["https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42", "https://example.com/?si=1", "https://github.com/apple/swift/blob/main/README.md?ref=main",
                  "https://example.com/a?utm=x&tag=1", "mailto:a@b.com?utm_source=x", "ftp://example.com/?utm_source=x", "https://bit.ly/3abcdef", "https://t.co/abc?amp=1",
                  "https://example.com/search?q=a+b&x=%2F#frag", "https://www.amazon.com/gp/help/customer/display.html?nodeId=123",
                  "https://notamazon.com/dp/B08N5WRWNW?ref=x", "https://amazon.evil.example/dp/B08N5WRWNW?tag=x", "https://www.reddit.com/r/swift/comments/abc/x/?context=3",
                  "https://www.amazon.com/dp/B08N5WRWNW", "not a url", "", "https://example.com/?", "https://example.com/?a=1&&b=2", "https://user:pw@example.com:8443/x?q=1"] {
            XCTAssertEqual(URLCleaner.clean(s), s, s)
        }
    }
    func testHostsAndParams() {
        XCTAssertTrue(URLCleaner.host("www.amazon.co.uk", matches: "amazon.*")); XCTAssertTrue(URLCleaner.host("amazon.de", matches: "amazon.*")); XCTAssertFalse(URLCleaner.host("amazonaws.com", matches: "amazon.*"))
        XCTAssertFalse(URLCleaner.host("amazon.evil.example", matches: "amazon.*")); XCTAssertFalse(URLCleaner.host("amazon", matches: "amazon.*"))
        XCTAssertTrue(URLCleaner.host("m.youtube.com", matches: "youtube.com")); XCTAssertFalse(URLCleaner.host("notyoutube.com", matches: "youtube.com")); XCTAssertTrue(URLCleaner.host("YouTube.com.", matches: "youtube.com"))
        let r = URLRule(name: "x", params: ["utm_*", "Ref", "*"])
        XCTAssertTrue(r.drops("utm_anything")); XCTAssertTrue(r.drops("ref")); XCTAssertFalse(r.drops("utm")); XCTAssertFalse(r.drops("reference"), "a lone * matches nothing")
        XCTAssertEqual(URLCleaner.amazonProductID("/Name/dp/B08N5WRWNW/ref=x"), "B08N5WRWNW"); XCTAssertEqual(URLCleaner.amazonProductID("/gp/aw/d/B08N5WRWNW"), "B08N5WRWNW"); XCTAssertNil(URLCleaner.amazonProductID("/dp/short")); XCTAssertNil(URLCleaner.amazonProductID("/product/B08N5WRWNW"))
    }
    func testEditableRules() throws {
        var rules = URLCleaner.defaultRules
        rules[rules.firstIndex { $0.name == "YouTube" }!].enabled = false
        rules.append(URLRule(name: "Mine", hosts: ["example.org"], params: ["foo*"]))
        XCTAssertEqual(URLCleaner.clean("https://youtu.be/x?si=1", rules: rules), "https://youtu.be/x?si=1")
        XCTAssertEqual(URLCleaner.clean("https://www.example.org/?foobar=1&bar=2", rules: rules), "https://www.example.org/?bar=2")
        XCTAssertEqual(URLCleaner.clean("https://example.com/?foobar=1", rules: rules), "https://example.com/?foobar=1")
        XCTAssertEqual(URLCleaner.clean("https://example.com/?utm_source=1", rules: []), "https://example.com/?utm_source=1")
        XCTAssertEqual(try JSONDecoder().decode([URLRule].self, from: JSONEncoder().encode(rules)), rules)
        XCTAssertEqual(Set(URLCleaner.defaultRules.map(\.id)).count, URLCleaner.defaultRules.count)
    }
    func testSingleURLAndText() {
        XCTAssertEqual(URLCleaner.singleURL("  https://a.com/x \n"), "https://a.com/x"); XCTAssertNil(URLCleaner.singleURL("https://a.com x")); XCTAssertNil(URLCleaner.singleURL("a.com")); XCTAssertNil(URLCleaner.singleURL("https://a.com\nhttps://b.com")); XCTAssertNil(URLCleaner.singleURL("javascript:alert(1)"))
        let r = URLCleaner.cleanText("See https://a.com/?utm_source=x. And (https://youtu.be/x?si=1) or https://en.wikipedia.org/wiki/Swift_(programming_language) https://b.com/ok")
        XCTAssertEqual(r.text, "See https://a.com/. And (https://youtu.be/x) or https://en.wikipedia.org/wiki/Swift_(programming_language) https://b.com/ok"); XCTAssertEqual(r.count, 2)
        XCTAssertEqual(URLCleaner.cleanText("nothing here").count, 0)
    }
    func testRewriteKeepsOtherTypes() throws {
        let old = "https://www.youtube.com/watch?v=a&si=b", new = "https://www.youtube.com/watch?v=a"
        let plist = try PropertyListSerialization.data(fromPropertyList: [[old], ["Rick"]], format: .binary, options: 0)
        let items: [URLPasteboard.Item] = [["public.utf8-plain-text": Data(old.utf8), "public.url": Data(old.utf8), "public.url-name": Data("Rick".utf8), "WebURLsWithTitlesPboardType": plist,
                                            "public.utf16-plain-text": old.data(using: .utf16LittleEndian)!]]
        let out = try XCTUnwrap(URLPasteboard.rewrite(items, from: old, to: new).first)
        XCTAssertEqual(String(data: out["public.utf8-plain-text"]!, encoding: .utf8), new); XCTAssertEqual(String(data: out["public.url"]!, encoding: .utf8), new)
        XCTAssertEqual(String(data: out["public.url-name"]!, encoding: .utf8), "Rick", "the title stays"); XCTAssertEqual(String(data: out["public.utf16-plain-text"]!, encoding: .utf16LittleEndian), new)
        let p = try PropertyListSerialization.propertyList(from: out["WebURLsWithTitlesPboardType"]!, format: nil) as? [[String]]; XCTAssertEqual(p, [[new], ["Rick"]])
        XCTAssertNotNil(out[URLPasteboard.marker])
    }
    func testAutoCleanGuard() {
        let dirty = "https://example.com/?utm_source=x", text = [NSPasteboard.PasteboardType.string.rawValue], rules = URLCleaner.defaultRules
        var g = AutoCleanGuard(); g.begin(changeCount: 5)
        XCTAssertEqual(g.decide(changeCount: 5, itemCount: 1, types: text, text: dirty, rules: rules), .skip(.unchanged), "what was copied before turning it on is left alone")
        XCTAssertEqual(g.decide(changeCount: 6, itemCount: 1, types: text, text: dirty, rules: rules), .clean(from: dirty, to: "https://example.com/"))
        g.wrote(changeCount: 7)
        XCTAssertEqual(g.decide(changeCount: 7, itemCount: 1, types: text + [URLPasteboard.marker], text: "https://example.com/", rules: rules), .skip(.ownWrite))
        XCTAssertEqual(g.decide(changeCount: 7, itemCount: 1, types: text, text: dirty, rules: rules), .skip(.unchanged))
        XCTAssertEqual(g.decide(changeCount: 8, itemCount: 1, types: text + [URLPasteboard.marker], text: dirty, rules: rules), .skip(.marked), "our item put back by a clipboard manager")
        XCTAssertEqual(g.decide(changeCount: 9, itemCount: 1, types: text, text: "https://example.com/", rules: rules), .skip(.alreadyClean))
        XCTAssertEqual(g.decide(changeCount: 10, itemCount: 1, types: text + ["public.rtf"], text: dirty, rules: rules), .skip(.notOnlyALink))
        XCTAssertEqual(g.decide(changeCount: 11, itemCount: 2, types: text, text: dirty, rules: rules), .skip(.notSingleItem))
        XCTAssertEqual(g.decide(changeCount: 12, itemCount: 1, types: text + [NSPasteboard.PasteboardType.concealed.rawValue], text: dirty, rules: rules), .skip(.privateData))
        XCTAssertEqual(g.decide(changeCount: 13, itemCount: 1, types: text, text: dirty + " and more", rules: rules), .skip(.notAURL))
        XCTAssertEqual(g.decide(changeCount: 14, itemCount: 1, types: text, text: dirty, rules: rules, busy: true), .skip(.busy))
        XCTAssertEqual(g.decide(changeCount: 15, itemCount: 1, types: text, text: dirty, rules: rules), .clean(from: dirty, to: "https://example.com/"))
    }
    @MainActor func testFeatureOnPrivatePasteboard() throws {
        let pb = NSPasteboard(name: .init("flowkit.test.clean-\(UUID())")); defer { pb.releaseGlobally() }
        let f = CleanURLFeature(pasteboard: pb); defer { f.auto = false; f.stop() }
        f.auto = false; try f.start()
        let dirty = "https://www.youtube.com/watch?v=a&si=b"
        pb.clearContents(); let i = NSPasteboardItem(); i.setString(dirty, forType: .string); i.setString(dirty, forType: .URL); i.setString("Video", forType: .init("public.url-name")); pb.writeObjects([i])
        XCTAssertEqual(f.cleanClipboard(), "Link cleaned"); XCTAssertEqual(pb.string(forType: .string), "https://www.youtube.com/watch?v=a"); XCTAssertEqual(pb.string(forType: .init("public.url-name")), "Video")
        XCTAssertEqual(f.cleanClipboard(), "The link is already clean")
        f.auto = true
        XCTAssertEqual(f.tick(), .skip(.unchanged))
        pb.clearContents(); pb.setString("https://example.com/?fbclid=1", forType: .string)
        XCTAssertEqual(f.tick(), .clean(from: "https://example.com/?fbclid=1", to: "https://example.com/")); XCTAssertEqual(pb.string(forType: .string), "https://example.com/")
        XCTAssertEqual(f.tick(), .skip(.ownWrite)); XCTAssertEqual(f.tick(), .skip(.unchanged))
        pb.clearContents(); pb.setString("Two: https://a.com/?utm_source=1 and https://youtu.be/x?si=2.", forType: .string)
        XCTAssertEqual(f.cleanClipboard(), "Cleaned 2 links; the clipboard now holds plain text"); XCTAssertEqual(pb.string(forType: .string), "Two: https://a.com/ and https://youtu.be/x.")
        XCTAssertEqual(f.tick(), .skip(.ownWrite), "the manual command's write is not picked up again either")
        XCTAssertEqual(f.launcherAnswer("https://a.com/?gclid=1")?.clean, "https://a.com/"); XCTAssertNil(f.launcherAnswer("https://a.com/")); XCTAssertNil(f.launcherAnswer("hello"))
    }
}

final class FinderShortcutTests: XCTestCase {
    func testClassify() {
        func k(_ c: Int, _ f: CGEventFlags, rep: Bool = false) -> FinderKeys.Key { FinderKeys.classify(keyCode: Int64(c), flags: f, autorepeat: rep) }
        XCTAssertEqual(k(kVK_ANSI_X, .maskCommand), .cut); XCTAssertEqual(k(kVK_ANSI_X, [.maskCommand, .maskShift]), .other); XCTAssertEqual(k(kVK_ANSI_V, .maskCommand), .paste)
        XCTAssertEqual(k(kVK_ANSI_V, [.maskCommand, .maskAlternate]), .other, "Finder's own move passes through"); XCTAssertEqual(k(kVK_F2, []), .rename); XCTAssertEqual(k(kVK_F2, [.maskSecondaryFn]), .rename)
        XCTAssertEqual(k(kVK_F2, .maskCommand), .other); XCTAssertEqual(k(kVK_ANSI_X, .maskCommand, rep: true), .other); XCTAssertEqual(k(kVK_ANSI_X, []), .other)
    }
    func testInterceptAndAction() {
        var cut = FinderCut()
        XCTAssertFalse(FinderKeys.intercept(.cut, finderInFront: false, cutPaste: true, rename: true, cut: cut, changeCount: 1))
        XCTAssertTrue(FinderKeys.intercept(.cut, finderInFront: true, cutPaste: true, rename: true, cut: cut, changeCount: 1)); XCTAssertFalse(FinderKeys.intercept(.cut, finderInFront: true, cutPaste: false, rename: true, cut: cut, changeCount: 1))
        XCTAssertFalse(FinderKeys.intercept(.paste, finderInFront: true, cutPaste: true, rename: true, cut: cut, changeCount: 1), "a plain ⌘V is Finder's")
        cut.copied(changeCount: 1, holdsFiles: true)
        XCTAssertTrue(FinderKeys.intercept(.paste, finderInFront: true, cutPaste: true, rename: true, cut: cut, changeCount: 1)); XCTAssertFalse(FinderKeys.intercept(.paste, finderInFront: true, cutPaste: true, rename: true, cut: cut, changeCount: 2))
        XCTAssertTrue(FinderKeys.intercept(.rename, finderInFront: true, cutPaste: false, rename: true, cut: cut, changeCount: 1)); XCTAssertFalse(FinderKeys.intercept(.rename, finderInFront: true, cutPaste: true, rename: false, cut: cut, changeCount: 1))
        XCTAssertFalse(FinderKeys.intercept(.other, finderInFront: true, cutPaste: true, rename: true, cut: cut, changeCount: 1))
        for k in [FinderKeys.Key.cut, .paste, .rename] { XCTAssertEqual(FinderKeys.action(k, editingText: true), .replay) }
        XCTAssertEqual(FinderKeys.action(.cut, editingText: false), .copyForCut); XCTAssertEqual(FinderKeys.action(.paste, editingText: false), .move); XCTAssertEqual(FinderKeys.action(.rename, editingText: false), .rename)
    }
    func testTextFieldGuard() {
        XCTAssertTrue(FinderKeys.isEditingText(role: "AXTextField", subrole: nil, editable: nil)); XCTAssertTrue(FinderKeys.isEditingText(role: "AXTextArea", subrole: nil, editable: nil))
        XCTAssertTrue(FinderKeys.isEditingText(role: "AXTextField", subrole: "AXSearchField", editable: nil)); XCTAssertTrue(FinderKeys.isEditingText(role: "AXGroup", subrole: nil, editable: true))
        XCTAssertTrue(FinderKeys.isEditingText(role: nil, subrole: nil, editable: nil), "no answer: stay out of the way")
        for r in ["AXOutline", "AXList", "AXBrowser", "AXScrollArea", "AXGroup", "AXTable"] { XCTAssertFalse(FinderKeys.isEditingText(role: r, subrole: nil, editable: nil), r) }
        XCTAssertFalse(FinderKeys.isEditingText(role: "AXOutline", subrole: nil, editable: false))
    }
    func testCutStateMachine() {
        var c = FinderCut(); XCTAssertFalse(c.shouldMove(changeCount: 0))
        c.copied(changeCount: 5, holdsFiles: true); XCTAssertTrue(c.shouldMove(changeCount: 5)); XCTAssertFalse(c.shouldMove(changeCount: 6))
        c.observe(changeCount: 5); XCTAssertEqual(c.armed, 5); c.observe(changeCount: 6); XCTAssertNil(c.armed, "copying something else ends the cut")
        c.copied(changeCount: 7, holdsFiles: false); XCTAssertNil(c.armed, "⌘X on text or nothing does not arm")
        c.copied(changeCount: 8, holdsFiles: true); c.moved(); XCTAssertFalse(c.shouldMove(changeCount: 8), "one ⌘V moves; the next one copies, as in Finder")
        c.copied(changeCount: 9, holdsFiles: true); c.cancel(); XCTAssertNil(c.armed)
        XCTAssertTrue(FinderCut.holdsFiles(["public.file-url", "public.utf8-plain-text"])); XCTAssertFalse(FinderCut.holdsFiles(["public.utf8-plain-text"]))
    }
    @MainActor func testFeatureOnPrivatePasteboard() throws {
        let pb = NSPasteboard(name: .init("flowkit.test.finder-\(UUID())")); defer { pb.releaseGlobally() }
        let f = FinderShortcutsFeature(pasteboard: pb); try f.start(); defer { f.stop() }
        XCTAssertFalse(f.wouldIntercept(.paste, finderInFront: true))
        pb.clearContents(); pb.writeObjects([URL(fileURLWithPath: "/tmp/a.txt") as NSURL]); f.noteCopied()
        XCTAssertTrue(f.wouldIntercept(.paste, finderInFront: true)); XCTAssertFalse(f.wouldIntercept(.paste, finderInFront: false))
        pb.clearContents(); pb.setString("x", forType: .string)
        XCTAssertFalse(f.wouldIntercept(.paste, finderInFront: true)); XCTAssertNil(f.cut.armed)
        f.renameF2 = false; XCTAssertFalse(f.wouldIntercept(.rename, finderInFront: true)); f.renameF2 = true
        // An unrelated key reaches the app untouched.
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true)!; XCTAssertTrue(EventHub.shared.dispatch(.keyDown, e))
    }
}

final class ScratchpadTests: XCTestCase {
    func testTabs() throws {
        var t = NoteTabs()
        t.open("a.md"); t.open("b.md"); XCTAssertEqual(t.files, ["a.md", "b.md"]); XCTAssertEqual(t.active, "b.md")
        t.open("a.md"); XCTAssertEqual(t.files, ["a.md", "b.md"]); t.open("c.md"); XCTAssertEqual(t.files, ["a.md", "c.md", "b.md"], "opens next to the active tab")
        t.close("c.md"); XCTAssertEqual(t.active, "b.md", "the right neighbour takes over"); t.close("b.md"); XCTAssertEqual(t.active, "a.md"); t.close("zzz.md"); XCTAssertEqual(t.files, ["a.md"])
        t.open("b.md"); t.open("c.md"); t.rename("b.md", to: "B.md"); XCTAssertEqual(t.files, ["a.md", "B.md", "c.md"]); t.rename("c.md", to: "a.md"); XCTAssertEqual(t.files, ["a.md", "B.md"]); XCTAssertEqual(t.active, "a.md")
        t = NoteTabs(files: ["a", "b", "c", "d"], active: "b"); t.prune { $0 != "b" && $0 != "c" }; XCTAssertEqual(t.files, ["a", "d"]); XCTAssertEqual(t.active, "d")
        t.prune { $0 == "a" }; XCTAssertEqual(t.active, "a"); t.prune { _ in false }; XCTAssertNil(t.active); XCTAssertEqual(t.files, [])
        t = NoteTabs(files: ["a", "b", "c"], active: "a"); t.move("a", by: 5); XCTAssertEqual(t.files, ["b", "c", "a"]); XCTAssertEqual(t.neighbour(of: "a", 1), "b"); XCTAssertEqual(t.neighbour(of: "b", -1), "a"); XCTAssertEqual(t.neighbour(of: nil, 1), "b")
        XCTAssertEqual(try JSONDecoder().decode(NoteTabs.self, from: JSONEncoder().encode(t)), t)
    }
    @MainActor func testTabsPersistAcrossLaunches() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = NotesFeature(); f.folder = dir.path; f.tabs = NoteTabs(); try f.start()
        f.new(); f.text = "# One\nfirst"; f.saveNow(); f.new(); f.text = "Two"; f.saveNow()
        XCTAssertEqual(f.tabs.files, ["One.md", "Two.md"]); XCTAssertEqual(f.tabs.active, "Two.md")
        f.select(tab: "One.md"); XCTAssertEqual(f.text, "# One\nfirst"); f.text = "# One\nedited"; f.stop()
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("One.md"), encoding: .utf8), "# One\nedited", "saved on stop")
        let g = NotesFeature(); try g.start()
        XCTAssertEqual(g.tabs.files, ["One.md", "Two.md"]); XCTAssertEqual(g.current?.title, "One"); XCTAssertEqual(g.text, "# One\nedited")
        g.close(tab: "One.md"); XCTAssertEqual(g.current?.title, "Two"); XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("One.md").path), "closing a tab keeps the file")
        g.close(tab: "Two.md"); XCTAssertTrue(g.isDraft); XCTAssertEqual(g.text, ""); g.stop()
        let h = NotesFeature(); h.tabs = NoteTabs(files: ["Two.md", "Gone.md"], active: "Gone.md"); try h.start()
        XCTAssertEqual(h.tabs.files, ["Two.md"], "tabs of deleted files are forgotten"); XCTAssertEqual(h.current?.title, "Two"); h.stop()
        h.folder = ""; h.tabs = NoteTabs()
    }
    func testPlainText() {
        let md = "# Title\n\nSome **bold**, *it*, _under_ and `code` with [a link](https://x.com).\n- one\n  - nested\n- [x] done\n1. first\n> quoted\n---\n```swift\nlet **x** = 1\n```\n![pic](a.png)"
        XCTAssertEqual(NoteExport.plainText(md), "Title\n\nSome bold, it, under and code with a link (https://x.com).\n• one\n  • nested\n• ☑ done\n1. first\nquoted\n\nlet **x** = 1\npic")
        XCTAssertEqual(NoteExport.plainText(""), ""); XCTAssertEqual(NoteExport.plainText("2 * 3 * 4 and snake_case_name"), "2 * 3 * 4 and snake_case_name")
    }
    func testExportFiles() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let md = "# Heading\n\nParagraph with **bold**.\n- item one\n```\ncode line\n```"
        try NoteExport.write(md, as: .markdown, title: "N", to: dir.appendingPathComponent("n.md")); XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("n.md"), encoding: .utf8), md)
        try NoteExport.write(md, as: .text, title: "N", to: dir.appendingPathComponent("n.txt")); XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("n.txt"), encoding: .utf8), "Heading\n\nParagraph with bold.\n• item one\ncode line")
        let u = dir.appendingPathComponent("n.pdf"); try NoteExport.write(md, as: .pdf, title: "N", to: u)
        let doc = try XCTUnwrap(PDFDocument(url: u)); XCTAssertEqual(doc.pageCount, 1); let s = doc.string ?? ""
        for w in ["Heading", "Paragraph with bold.", "item one", "code line"] { XCTAssertTrue(s.contains(w), "\(w) in \(s)") }; XCTAssertFalse(s.contains("**")); XCTAssertEqual(doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String, "N")
        let long = (1...400).map { "Line \($0) of a long note that should wrap onto several pages." }.joined(separator: "\n")
        XCTAssertGreaterThan(PDFDocument(data: try NoteExport.pdf(long, title: "L"))!.pageCount, 3)
        XCTAssertEqual(PDFDocument(data: try NoteExport.pdf("", title: "E"))?.pageCount, 1, "an empty note is one blank page, not an endless loop")
        XCTAssertThrowsError(try NoteExport.write(md, as: .markdown, title: "N", to: dir.appendingPathComponent("missing/n.md")))
    }
    @MainActor func testExportFromFeature() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let f = NotesFeature(); f.folder = dir.appendingPathComponent("notes").path; f.tabs = NoteTabs(); try f.start(); defer { f.stop(); f.folder = ""; f.tabs = NoteTabs() }
        f.new(); f.text = "# Plan\n- a"; f.saveNow()
        let ok = await f.exportFile(.text, to: dir.appendingPathComponent("plan.txt")); XCTAssertTrue(ok); XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("plan.txt"), encoding: .utf8), "Plan\n• a")
        let bad = await f.exportFile(.pdf, to: dir.appendingPathComponent("nope/plan.pdf")); XCTAssertFalse(bad); XCTAssertNotNil(f.message, "errors reach the user")
    }
}
