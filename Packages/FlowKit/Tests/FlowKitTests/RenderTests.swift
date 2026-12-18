import XCTest
import SwiftUI
import QoLCore
@testable import FlowKit

/// FLOWKIT_RENDER=<folder> swift test --filter RenderTests   writes pictures of the main views.
@MainActor final class RenderTests: XCTestCase {
    private var out: URL!
    private func shot<V: View>(_ name: String, _ size: CGSize, _ v: V) throws {
        // FLOWKIT_RENDER_ONLY=launcher,clipboard renders only pictures whose names start with one of these.
        if let only = ProcessInfo.processInfo.environment["FLOWKIT_RENDER_ONLY"], !only.split(separator: ",").contains(where: { name.hasPrefix($0) }) { return }
        for dark in [false, true] {
            let h = NSHostingView(rootView: v.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
            let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua); w.contentView = h; h.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            let r = h.bitmapImageRepForCachingDisplay(in: h.bounds)!; w.appearance!.performAsCurrentDrawingAppearance { h.cacheDisplay(in: h.bounds, to: r) }
            try r.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }
    func testRender() throws {
        guard let p = ProcessInfo.processInfo.environment["FLOWKIT_RENDER"] else { throw XCTSkip("FLOWKIT_RENDER is not set") }
        out = URL(fileURLWithPath: p); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // Offscreen snapshots cannot capture real Liquid Glass, so draw the macOS 15 fallback.
        GlassStyle.forceFallback = true; defer { GlassStyle.forceFallback = false }
        let l = LauncherFeature(); try l.start(); l.model.setApps(AppIndex.scan()); l.model.prepare()
        l.model.query = "s"; try shot("launcher", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.handle(.actions); try shot("launcher-actions", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.handle(.back)
        l.model.query = "18% of 240"; try shot("launcher-answer", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.model.query = "define window"; try shot("launcher-define", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.model.query = "zzqqxx"; try shot("launcher-none", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.suggestionCount = 0; l.model.query = ""; try shot("launcher-start", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.suggestionCount = 8; l.compact = true; try shot("launcher-empty", CGSize(width: 720, height: 460), LauncherView(f: l, m: l.model)); l.compact = false
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }; let pb = NSPasteboard(name: .init("flowkit.render")), c = ClipboardFeature(directory: dir.appendingPathComponent("c"), pasteboard: pb); c.ocr = false; try c.start()
        for s in ["Meeting moved to Thursday, 14:00.\nPlease confirm.", "#ff8800", "https://www.apple.com/macos", "let total = items.reduce(0, +)"] { pb.clearContents(); pb.setString(s, forType: .string); c.tick() }; c.pin(c.entries[2]); try shot("clipboard", CGSize(width: 760, height: 460), ClipboardPanel(f: c, m: c.list)); try shot("widget-clipboard", CGSize(width: 310, height: 120), ClipboardWidget(f: c)); pb.releaseGlobally()
        let n = NotesFeature(); n.folder = dir.appendingPathComponent("n").path; try n.start(); for s in ["# Groceries\nMilk, bread", "Ideas for the garden\nTomatoes"] { n.new(); n.text = s; n.saveNow() }; n.reload(); RunLoop.main.run(until: Date().addingTimeInterval(0.3)); try shot("notes", CGSize(width: 700, height: 440), NotesPanel(f: n, close: {})); try shot("widget-notes", CGSize(width: 310, height: 120), NotesWidget(f: n)); n.folder = ""
        let t = TextToolsFeature(); t.input = #"{"name":"BigQoL","ok":true,"list":[1,2]}"#; try shot("text-tools", CGSize(width: 780, height: 480), TextToolsPanel(f: t, close: {}))
        try shot("emoji", CGSize(width: 420, height: 420), EmojiPanel(f: EmojiFeature())); try shot("translate", CGSize(width: 520, height: 360), TranslatePanel(f: TranslateFeature(), close: {})); try shot("definition", CGSize(width: 440, height: 320), DefinitionPanel(word: "harbour"))
        let a = AIChatFeature(); try shot("chat-empty", CGSize(width: 720, height: 520), ChatPanel(f: a, s: .shared, close: {})); try shot("message", CGSize(width: 500, height: 260), MessageText(text: "# Result\nUse **two** steps:\n- copy\n- paste\n\n```swift\nlet x = 1\nprint(x)\n```\nDone.").padding())
        try shot("agent", CGSize(width: 600, height: 500), AgentPanel(f: AgentFeature(), close: {})); try shot("localsend", CGSize(width: 420, height: 380), LocalSendPanel(f: LocalSendFeature(), close: {})); try shot("images", CGSize(width: 420, height: 400), ImageToolsPanel(f: BackgroundRemoverFeature(), close: {})); let mt = MediaToolsFeature(); for t in MediaTab.allCases { mt.tab = t; try shot("media-\(t.rawValue.lowercased())", CGSize(width: 600, height: 640), MediaToolsPanel(f: mt, close: {}).frame(height: 640)) }; try shot("transcribe", CGSize(width: 480, height: 380), TranscribePanel(f: VoiceFeature(), close: {})); try shot("dictation", CGSize(width: 380, height: 110), DictationPanel(f: VoiceFeature()))
        let b = BookmarksFeature(); b.links = [.init(url: "https://developer.apple.com/swift", title: "Swift – Apple Developer", tags: ["dev"]), .init(url: "https://example.com", title: "Example", read: true)]; try shot("bookmarks", CGSize(width: 500, height: 440), BookmarksPanel(f: b, close: {})); b.links = []
        let h = HabitsFeature(); h.habits = [Habit(name: "Read", days: Set((0..<5).map { Dates.dayKey(Date().addingTimeInterval(Double(-$0) * 86400)) })), Habit(name: "Run", weekdays: [2, 4, 6])]; try shot("widget-habits", CGSize(width: 310, height: 120), HabitsView(f: h, days: 7).padding(6))
        let all = FlowKit.features(); for f in all { if let v = f.settingsView { try shot("settings-\(f.id)", CGSize(width: 620, height: 560), ScrollView { v.padding(20) }) }; for w in f.notchWidgets where !["clipboard.recent", "notes.quick"].contains(w.id) { try shot("widget-\(w.id)", w.size == .small ? CGSize(width: 150, height: 120) : w.size == .medium ? CGSize(width: 310, height: 120) : CGSize(width: 620, height: 220), w.view()) } }
        h.habits = []; l.stop(); c.stop(); n.stop()
    }
}
