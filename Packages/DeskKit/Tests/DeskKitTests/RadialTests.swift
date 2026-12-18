import XCTest
import Carbon.HIToolbox
import QoLCore
@testable import DeskKit

final class RadialGeometryTests: XCTestCase {
    func slice(_ dx: Double, _ dy: Double, _ n: Int, dead: Double = 30, outer: Double? = nil) -> Int? {
        RadialGeometry.slice(dx: dx, dy: dy, count: n, deadZone: dead, outer: outer)
    }
    func testAngles() {
        XCTAssertEqual(RadialGeometry.angle(dx: 0, dy: 1), 0, accuracy: 1e-9, "up")
        XCTAssertEqual(RadialGeometry.angle(dx: 1, dy: 0), 90, accuracy: 1e-9, "right")
        XCTAssertEqual(RadialGeometry.angle(dx: 0, dy: -1), 180, accuracy: 1e-9, "down")
        XCTAssertEqual(RadialGeometry.angle(dx: -1, dy: 0), 270, accuracy: 1e-9, "left")
    }
    func testFourSlicesAreCentredOnTheAxes() {
        XCTAssertEqual(slice(0, 100, 4), 0); XCTAssertEqual(slice(100, 0, 4), 1); XCTAssertEqual(slice(0, -100, 4), 2); XCTAssertEqual(slice(-100, 0, 4), 3)
        XCTAssertEqual(slice(-10, 100, 4), 0, "just left of the top is still the top slice")
        XCTAssertEqual(slice(99, 100, 4), 0, "just under 45°"); XCTAssertEqual(slice(101, 100, 4), 1, "just past 45°")
    }
    func testBoundariesBelongToTheNextSliceClockwise() {
        // Eight slices are 45° wide; slice 1 runs from 22.5° to 67.5°.
        let r = 100.0
        func at(_ deg: Double) -> Int? { slice(r * sin(deg * .pi / 180), r * cos(deg * .pi / 180), 8) }
        XCTAssertEqual(at(22.4), 0); XCTAssertEqual(at(22.6), 1); XCTAssertEqual(at(67.6), 2); XCTAssertEqual(at(337.6), 0); XCTAssertEqual(at(359.99), 0)
        for i in 0..<12 { XCTAssertEqual(slice(r * sin(Double(i) * 30 * .pi / 180), r * cos(Double(i) * 30 * .pi / 180), 12), i) }
    }
    func testDeadCentreAndOuterEdge() {
        XCTAssertNil(slice(0, 0, 8), "dead centre"); XCTAssertNil(slice(0, 29.9, 8)); XCTAssertEqual(slice(0, 30, 8), 0, "the edge of the dead zone counts")
        XCTAssertNil(slice(15, 15, 8), "inside the dead zone at an angle")
        XCTAssertEqual(slice(0, 500, 8), 0, "no outer limit while hovering"); XCTAssertNil(slice(0, 500, 8, outer: 130), "clicks beyond the wheel")
        XCTAssertNil(slice(0, 100, 0), "nothing to choose")
    }
    func testFewerThanFourSlicesLeaveEmptyPlaces() {
        XCTAssertEqual(RadialGeometry.segments(2), 4); XCTAssertEqual(RadialGeometry.segments(9), 9); XCTAssertEqual(RadialGeometry.segments(40), 12)
        XCTAssertEqual(slice(100, 0, 2), 1); XCTAssertNil(slice(0, -100, 2), "an empty segment"); XCTAssertNil(slice(-100, 0, 2))
    }
    func testNearestForArrowKeys() {
        XCTAssertEqual(RadialGeometry.nearest(toAngle: 0, count: 8), 0); XCTAssertEqual(RadialGeometry.nearest(toAngle: 90, count: 8), 2)
        XCTAssertEqual(RadialGeometry.nearest(toAngle: 270, count: 8), 6); XCTAssertEqual(RadialGeometry.nearest(toAngle: 180, count: 2), 1, "only filled slices")
        XCTAssertEqual(RadialGeometry.nearest(toAngle: 350, count: 5), 0, "wraps round"); XCTAssertNil(RadialGeometry.nearest(toAngle: 0, count: 0))
    }
}

final class RadialProfileTests: XCTestCase {
    let a = RadialSlice("A", .url("a.com")), b = RadialSlice("B", .url("b.com"))
    func testResolution() {
        var c = RadialConfig(defaultProfile: RadialProfile(name: "Default", slices: [a]))
        c.appProfiles = [RadialProfile(name: "Empty", apps: ["com.x"], slices: []),
                         RadialProfile(name: "X", apps: ["com.x", "com.y"], slices: [b]),
                         RadialProfile(name: "Y again", apps: ["com.y"], slices: [a, b])]
        XCTAssertEqual(c.profile(for: nil).name, "Default"); XCTAssertEqual(c.profile(for: "").name, "Default")
        XCTAssertEqual(c.profile(for: "com.other").name, "Default")
        XCTAssertEqual(c.profile(for: "com.x").name, "X", "an empty profile falls through")
        XCTAssertEqual(c.profile(for: "com.y").name, "X", "the first match wins")
        XCTAssertEqual(c.profile(for: "COM.X").name, "Default", "bundle ids are exact")
    }
    func testStarterIsUsable() {
        let s = RadialConfig.starter.defaultProfile.slices
        XCTAssertTrue((RadialConfig.minSegments...RadialConfig.maxSlices).contains(s.count))
        XCTAssertFalse(s.contains { if case .command = $0.action { true } else { false } }, "nothing that depends on another feature")
        for x in s { if case .symbol(let n)? = x.icon { XCTAssertNotNil(NSImage(systemSymbolName: n, accessibilityDescription: nil), n) } }
        for k in RadialAction.Kind.allCases { XCTAssertNotNil(NSImage(systemSymbolName: k.symbol, accessibilityDescription: nil), k.symbol); XCTAssertEqual(k.blank.kind, k) }
    }
}

final class RadialJSONTests: XCTestCase {
    func sample() -> RadialConfig {
        var c = RadialConfig.starter
        c.defaultProfile.slices.append(RadialSlice("Run", icon: .app(bundleID: "com.apple.Terminal"), .command(id: "window-snap.left")))
        c.defaultProfile.slices.append(RadialSlice("Daily", .shortcut(name: "Daily “Log”")))
        c.appProfiles = [RadialProfile(name: "Safari", apps: ["com.apple.Safari"], slices: [
            RadialSlice("Deep", .submenu([RadialSlice("Deeper", .submenu([RadialSlice("Docs", .file(path: "/tmp/ä b.txt"))]))])),
            RadialSlice("Find", .keys(Hotkey(kVK_ANSI_F, [.command, .shift]))),
        ])]
        return c
    }
    func testRoundTrip() throws {
        let c = sample(), data = try c.exportJSON()
        let back = try RadialConfig.importJSON(data)
        XCTAssertEqual(back.config, c); XCTAssertTrue(back.warnings.isEmpty)
        XCTAssertEqual(try back.config.exportJSON(), data, "stable output")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"type\" : \"keys\"")); XCTAssertTrue(text.contains("\"bundleID\" : \"com.apple.Safari\"")); XCTAssertTrue(text.contains("\"symbol\" : \"doc.on.doc\""))
    }
    func testHandWrittenFileWithoutIds() throws {
        let json = """
        {"defaultProfile": {"name": "Mine", "slices": [
            {"label": "Mail", "action": {"type": "app", "bundleID": "com.apple.mail"}},
            {"label": "Web", "icon": {"symbol": "globe"}, "action": {"type": "url", "url": "example.com"}},
            {"label": "More", "action": {"type": "submenu"}}
        ]}}
        """
        let c = try RadialConfig.importJSON(Data(json.utf8)).config
        XCTAssertEqual(c.defaultProfile.slices.map(\.label), ["Mail", "Web", "More"]); XCTAssertEqual(c.defaultProfile.slices[1].icon, .symbol("globe"))
        XCTAssertEqual(c.defaultProfile.slices[2].action, .submenu([])); XCTAssertTrue(c.appProfiles.isEmpty)
        XCTAssertEqual(Set(c.defaultProfile.slices.map(\.id)).count, 3)
    }
    func testSanitizes() throws {
        var c = sample()
        c.defaultProfile.slices = (0..<15).map { RadialSlice("\($0)", .url("x.com")) }
        let dup = UUID(); c.defaultProfile.slices[1].id = dup; c.defaultProfile.slices[2].id = dup
        var deep = RadialSlice("leaf", .url("x.com"))
        for i in 0..<6 { deep = RadialSlice("level \(i)", .submenu([deep])) }
        c.appProfiles[0].slices = [deep]; c.appProfiles[0].apps = ["a", "", "a", "b"]
        let r = try RadialConfig.importJSON(c.exportJSON())
        XCTAssertEqual(r.config.defaultProfile.slices.count, 12); XCTAssertEqual(r.warnings.count, 2)
        XCTAssertEqual(Set(r.config.defaultProfile.slices.map(\.id)).count, 12, "duplicate ids are replaced")
        var depth = 0, s = r.config.appProfiles[0].slices
        while let inner = s.first?.submenu { depth += 1; s = inner }
        XCTAssertEqual(depth, RadialConfig.maxDepth, "nesting is cut at the limit"); XCTAssertTrue(s.isEmpty)
        XCTAssertEqual(r.config.appProfiles[0].apps, ["a", "b"])
    }
    func testRejects() {
        for bad in ["", "[]", "{\"defaultProfile\": {}}", "{\"version\": 99, \"defaultProfile\": {\"name\": \"x\", \"slices\": []}}",
                    "{\"defaultProfile\": {\"name\": \"x\", \"slices\": [{\"action\": {\"type\": \"rm\"}}]}}"] {
            XCTAssertThrowsError(try RadialConfig.importJSON(Data(bad.utf8)), bad)
        }
        XCTAssertThrowsError(try RadialConfig.importJSON(Data(count: 2_000_000)))
    }
    func testURLs() {
        XCTAssertEqual(RadialAction.normalizedURL(" example.com/a ")?.absoluteString, "https://example.com/a")
        XCTAssertEqual(RadialAction.normalizedURL("mailto:a@b.c")?.scheme, "mailto")
        for bad in ["", "javascript:alert(1)", "JavaScript:x", "file:///etc", "data:text/html,x", "https://", "two words"] { XCTAssertNil(RadialAction.normalizedURL(bad), bad) }
    }
}

final class RadialNavigatorTests: XCTestCase {
    let leaf = RadialSlice("Leaf", .url("x.com"))
    lazy var inner = RadialSlice("Inner", .submenu([leaf, RadialSlice("Other", .url("y.com"))]))
    lazy var outer = RadialSlice("Outer", .submenu([inner]))
    lazy var top = [RadialSlice("One", .url("1.com")), outer, RadialSlice("Three", .url("3.com"))]

    func testSubmenuStack() {
        var n = RadialNavigator(title: "Default", slices: top)
        XCTAssertEqual(n.depth, 1); XCTAssertEqual(n.activate(1), .pushed); XCTAssertEqual(n.path, ["Default", "Outer"]); XCTAssertNil(n.selected)
        XCTAssertEqual(n.activate(0), .pushed); XCTAssertEqual(n.path, ["Default", "Outer", "Inner"]); XCTAssertEqual(n.slices.count, 2)
        XCTAssertEqual(n.activate(0), .run(leaf)); XCTAssertEqual(n.depth, 3, "running does not change the stack")
        XCTAssertEqual(n.handle(.escape), .popped); XCTAssertEqual(n.path, ["Default", "Outer"]); XCTAssertEqual(n.selected, 0, "the submenu we came from")
        XCTAssertEqual(n.handle(.back), .popped); XCTAssertEqual(n.selected, 1); XCTAssertEqual(n.depth, 1)
        XCTAssertEqual(n.handle(.escape), .close, "back at the top closes")
        XCTAssertEqual(n.activate(7), .nothing)
    }
    func testKeys() {
        var n = RadialNavigator(title: "D", slices: top)
        XCTAssertEqual(n.handle(.enter), .nothing, "nothing selected yet")
        XCTAssertEqual(n.handle(.next), .nothing); XCTAssertEqual(n.selected, 0)
        _ = n.handle(.previous); XCTAssertEqual(n.selected, 2, "wraps"); _ = n.handle(.next); XCTAssertEqual(n.selected, 0)
        _ = n.handle(.right); XCTAssertEqual(n.selected, 1, "four places: right is the second"); _ = n.handle(.down); XCTAssertEqual(n.selected, 2)
        _ = n.handle(.up); XCTAssertEqual(n.selected, 0)
        XCTAssertEqual(n.handle(.number(3)), .run(top[2])); XCTAssertEqual(n.handle(.number(4)), .nothing, "no fourth slice")
        XCTAssertEqual(n.handle(.number(2)), .pushed)
        n.hover(5); XCTAssertNil(n.selected, "hovering an empty place"); n.hover(0); XCTAssertEqual(n.selectedSlice, inner)
        XCTAssertEqual(n.handle(.enter), .pushed); XCTAssertEqual(n.handle(.number(1)), .run(leaf))
    }
    func testNumberZeroAndExtraKeys() {
        let twelve = (1...12).map { RadialSlice("\($0)", .url("x.com")) }
        var n = RadialNavigator(title: "D", slices: twelve + [RadialSlice("13", .url("x.com"))])
        XCTAssertEqual(n.slices.count, 12, "never more than twelve")
        XCTAssertEqual(n.handle(.number(0)), .run(twelve[9])); XCTAssertEqual(n.handle(.number(11)), .run(twelve[10])); XCTAssertEqual(n.handle(.number(12)), .run(twelve[11]))
    }
    func testDepthLimit() {
        var s = RadialSlice("leaf", .url("x.com"))
        for i in 0..<8 { s = RadialSlice("\(i)", .submenu([s])) }
        var n = RadialNavigator(title: "D", slices: [s]), pushes = 0
        while n.activate(0) == .pushed { pushes += 1 }
        XCTAssertEqual(pushes, RadialConfig.maxDepth)
    }
    func testHoldRelease() {
        XCTAssertEqual(RadialHold.release(heldFor: 0.1, selected: nil, moved: false), .stayOpen, "a tap leaves it open")
        XCTAssertEqual(RadialHold.release(heldFor: 1, selected: nil, moved: false), .stayOpen, "held without pointing")
        XCTAssertEqual(RadialHold.release(heldFor: 1, selected: 2, moved: true), .activate(2))
        XCTAssertEqual(RadialHold.release(heldFor: 0.1, selected: 2, moved: true), .activate(2), "a quick flick")
        XCTAssertEqual(RadialHold.release(heldFor: 1, selected: nil, moved: true), .close, "pointed, then came back to the centre")
    }
}

final class RadialGuardTests: XCTestCase {
    let refs: [RadialCommandGate.Ref] = [
        .init(id: "cleanup.empty-trash", title: "Empty Trash", isDestructive: true),
        .init(id: "window-snap.left", title: "Left Half", isDestructive: false),
        .init(id: "radial-menu.show", title: "Show Radial Menu", isDestructive: false),
        .init(id: "a.b", title: "a thing", isDestructive: false),
        .init(id: "a.b", title: "a thing", isDestructive: false),
    ]
    func testDecide() {
        XCTAssertEqual(RadialCommandGate.decide("window-snap.left", among: refs), .run)
        XCTAssertEqual(RadialCommandGate.decide("cleanup.empty-trash", among: refs), .confirm(title: "Empty Trash"), "destructive asks every time")
        XCTAssertEqual(RadialCommandGate.decide("gone.away", among: refs), .unavailable, "feature off")
        XCTAssertEqual(RadialCommandGate.decide("radial-menu.show", among: refs), .refused, "never itself")
        XCTAssertEqual(RadialCommandGate.decide("", among: refs), .refused)
    }
    func testChoices() {
        let c = RadialCommandGate.choices(refs)
        XCTAssertEqual(c.map(\.id), ["a.b", "window-snap.left", "cleanup.empty-trash"], "safe first, destructive last, no duplicates, not itself")
    }
    @MainActor func testDestructiveNeverRunsUnconfirmed() {
        // Under test `confirm` always answers no, so a destructive command must not run.
        var ran = false
        let f = TestFeature(); f.cmds = [QoLCommand(id: "test-radial.wipe", title: "Wipe", icon: "trash", isDestructive: true, availableWhenOff: true) { ran = true }]
        let reg = FeatureRegistry(); reg.register([f])
        let refs = reg.commands.map { RadialCommandGate.Ref(id: $0.id, title: $0.title, isDestructive: $0.isDestructive) }
        if case .confirm = RadialCommandGate.decide("test-radial.wipe", among: refs) {
            if confirm("x", "y", button: "Run") { reg.run(command: "test-radial.wipe") }
        } else { XCTFail("must ask") }
        XCTAssertFalse(ran)
    }
}

@MainActor private final class TestFeature: Feature {
    var cmds: [QoLCommand] = []
    init() { super.init(FeatureInfo(id: "test-radial", title: "T", summary: "", icon: "circle", category: .windows)) }
    override var commands: [QoLCommand] { cmds }
}

@MainActor final class RadialFeatureTests: XCTestCase {
    func testOffByDefaultAndCommand() {
        let f = RadialMenuFeature()
        XCTAssertFalse(f.info.enabledByDefault); XCTAssertEqual(f.info.permissions, [.accessibility])
        XCTAssertEqual(f.commands.map(\.id), ["radial-menu.show"]); XCTAssertNotNil(f.commands[0].defaultHotkey)
        XCTAssertNotNil(NSImage(systemSymbolName: f.info.icon, accessibilityDescription: nil))
    }
    func testStartStopLeavesNothing() throws {
        let f = RadialMenuFeature()
        f.mouseTrigger = .middle; try f.start(); f.stop()
        f.mouseTrigger = .off; try f.start(); XCTAssertNil(f.nav); f.stop(); XCTAssertNil(f.nav)
    }
    func testMouseTriggerMatching() {
        XCTAssertTrue(RadialMouseTrigger.middle.matchesDown(.otherMouseDown, button: 2, flags: [], modifier: .controlOption))
        XCTAssertFalse(RadialMouseTrigger.middle.matchesDown(.otherMouseDown, button: 3, flags: [], modifier: .controlOption))
        XCTAssertTrue(RadialMouseTrigger.button4.matchesDown(.otherMouseDown, button: 3, flags: [], modifier: .controlOption))
        XCTAssertTrue(RadialMouseTrigger.modifierRightClick.matchesDown(.rightMouseDown, button: 1, flags: [.maskControl, .maskAlternate], modifier: .controlOption))
        XCTAssertFalse(RadialMouseTrigger.modifierRightClick.matchesDown(.rightMouseDown, button: 1, flags: [], modifier: .controlOption), "a plain right-click")
        XCTAssertFalse(RadialMouseTrigger.off.matchesDown(.otherMouseDown, button: 2, flags: [], modifier: .controlOption))
    }
    func testEditorPaths() {
        let leaf = RadialSlice("Leaf", .url("x.com"))
        let top = [RadialSlice("A", .url("a.com")), RadialSlice("Sub", .submenu([RadialSlice("Sub2", .submenu([leaf]))]))]
        XCTAssertEqual(RadialSettings.slices(in: top, at: []), top); XCTAssertEqual(RadialSettings.slices(in: top, at: [1, 0]), [leaf])
        XCTAssertEqual(RadialSettings.slices(in: top, at: [0]), [], "not a submenu")
        let changed = RadialSettings.replacing(top, at: [1, 0], with: [leaf, leaf])
        XCTAssertEqual(RadialSettings.slices(in: changed, at: [1, 0]).count, 2); XCTAssertEqual(changed[0], top[0])
        XCTAssertEqual(RadialSettings.replacing(top, at: [5], with: []), top)
    }
    func testKeyFlags() {
        XCTAssertEqual(Hotkey(kVK_ANSI_C, [.command, .shift]).eventFlags, [.maskCommand, .maskShift])
        XCTAssertEqual(Hotkey(kVK_ANSI_C, [.control, .option]).eventFlags, [.maskControl, .maskAlternate])
    }
}
