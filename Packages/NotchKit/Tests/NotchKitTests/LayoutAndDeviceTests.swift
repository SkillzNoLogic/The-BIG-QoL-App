import XCTest
import SwiftUI
import QoLCore
@testable import NotchKit

@MainActor final class LayoutAndDeviceTests: XCTestCase {
    override func setUp() { super.setUp(); Fake.clear() }
    private func w(_ id: String, _ size: NotchWidget.Size = .small) -> NotchWidget { NotchWidget(id: id, title: id.uppercased(), icon: "star", size: size) { EmptyView() } }
    private func fresh() -> NotchFeature {
        let f = NotchFeature(); f.home = Arrangement(); f.tabs = Arrangement(); f.homeByDisplay = [:]; f.tabsByDisplay = [:]; f.folders = Folders(); return f
    }

    // MARK: Order per display

    func testResolutionAndFallback() {
        var s = ArrangementSet(global: Arrangement(order: ["b", "a"]))
        XCTAssertEqual(s.resolved(for: nil).order, ["b", "a"]); XCTAssertEqual(s.resolved(for: "X").order, ["b", "a"], "no own order: global")
        XCTAssertFalse(s.isCustom("X")); XCTAssertFalse(s.isCustom(nil))
        s.setCustom(true, for: "X"); XCTAssertTrue(s.isCustom("X")); XCTAssertEqual(s.resolved(for: "X"), s.global, "starts as a copy")
        s.edit(for: "X") { $0.move("a", before: "b", among: ["a", "b"]); $0.hidden.insert("b") }
        XCTAssertEqual(s.resolved(for: "X").visible(["a", "b"]), ["a"]); XCTAssertEqual(s.resolved(for: nil).visible(["a", "b"]), ["b", "a"], "global untouched")
        s.edit(for: "Y") { $0.hidden.insert("a") }; XCTAssertEqual(s.global.hidden, ["a"], "a display without own order edits the global one"); XCTAssertNil(s.displays["Y"])
        s.edit(for: nil) { $0.hidden = [] }; XCTAssertEqual(s.resolved(for: "X").hidden, ["b"])
        s.setCustom(true, for: "X"); XCTAssertEqual(s.resolved(for: "X").hidden, ["b"], "turning on again keeps it")
        s.setCustom(false, for: "X"); XCTAssertEqual(s.resolved(for: "X"), s.global)
        s.setCustom(true, for: "Z"); s.editAll { $0.hidden.insert("q") }; XCTAssertTrue(s.global.hidden.contains("q")); XCTAssertTrue(s.displays["Z"]!.hidden.contains("q"))
    }
    func testDisplaysUseTheirOwnOrder() {
        let f = fresh()
        let withID = ScreenInfo(id: 5, uuid: "UUID-5", name: "Studio", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertNil(Fake.external.stableID, "invented id is not stable"); XCTAssertEqual(withID.stableID, "UUID-5")
        let a = NotchDisplay(feature: f, layout: NotchLayout(screen: withID)), b = NotchDisplay(feature: f, layout: NotchLayout(screen: Fake.external))
        for d in [a, b] { d.widgetSource = { [self] in [w("x"), w("y"), w("z"), w("p", .page), w("q", .page)] } }
        f.home.hidden = ["z"]; XCTAssertEqual(a.visibleTiles.map(\.id), ["x", "y"]); XCTAssertEqual(b.visibleTiles.map(\.id), ["x", "y"])
        f.setCustom(true, for: "UUID-5"); XCTAssertTrue(f.isCustom("UUID-5"))
        a.editHome { $0.hidden = []; $0.move("z", before: "x", among: ["x", "y", "z"]) }
        f.tabsSet.edit(for: "UUID-5") { $0.hidden = ["p"] }
        XCTAssertEqual(a.visibleTiles.map(\.id), ["z", "x", "y"]); XCTAssertEqual(a.visiblePages.map(\.id), ["q"])
        XCTAssertEqual(b.visibleTiles.map(\.id), ["x", "y"], "display without a stable id follows the global order"); XCTAssertEqual(b.visiblePages.map(\.id), ["p", "q"])
        b.editHome { $0.hidden = [] }; XCTAssertEqual(f.home.hidden, [])
        XCTAssertEqual(Settings.load("notch.homeByDisplay", as: [String: Arrangement].self)?["UUID-5"]?.order.first, "z", "persisted")
        f.setCustom(false, for: "UUID-5"); XCTAssertEqual(a.visibleTiles.map(\.id), ["x", "y", "z"]); XCTAssertTrue(f.homeByDisplay.isEmpty); XCTAssertTrue(f.tabsByDisplay.isEmpty)
    }

    // MARK: Folders

    func testStackAndRemove() {
        var f = Folders()
        XCTAssertNil(f.stack("a", onto: "a")); XCTAssertNil(f.stack("folder.x", onto: "a"), "no folders in folders"); XCTAssertNil(f.stack("a", onto: "folder.none"))
        let r = f.stack("b", onto: "a", newID: "folder.1")
        XCTAssertEqual(r?.folder, "folder.1"); XCTAssertEqual(r?.created, true); XCTAssertEqual(f.folder("folder.1")?.members, ["a", "b"])
        XCTAssertEqual(f.stack("c", onto: "b")?.folder, "folder.1", "onto a member joins its folder"); XCTAssertEqual(f.stack("d", onto: "folder.1")?.created, false)
        XCTAssertEqual(f.folder("folder.1")?.members, ["a", "b", "c", "d"]); XCTAssertEqual(f.stack("c", onto: "a")?.created, false, "already there")
        XCTAssertEqual(f.remove("c"), FolderChange(folder: "folder.1", released: ["c"], dissolved: false)); XCTAssertNil(f.remove("c"))
        XCTAssertEqual(f.remove("a"), FolderChange(folder: "folder.1", released: ["a"], dissolved: false))
        XCTAssertEqual(f.remove("b"), FolderChange(folder: "folder.1", released: ["d", "b"], dissolved: true), "last one left takes the place, nothing stays stacked")
        XCTAssertTrue(f.isEmpty); XCTAssertNil(f.folder(containing: "d"))
        // Moving between folders dissolves the one left behind.
        f.stack("b", onto: "a", newID: "folder.1"); f.stack("d", onto: "c", newID: "folder.2")
        let m = f.stack("a", onto: "folder.2"); XCTAssertEqual(m?.left, FolderChange(folder: "folder.1", released: ["b"], dissolved: true))
        XCTAssertNil(f.folder("folder.1")); XCTAssertEqual(f.folder("folder.2")?.members, ["c", "d", "a"])
        XCTAssertEqual(f.dissolve("folder.2")?.released, ["c", "d", "a"]); XCTAssertTrue(f.isEmpty); XCTAssertNil(f.dissolve("folder.2"))
    }
    func testEntries() {
        var f = Folders(); f.stack("c", onto: "a", newID: "folder.1"); f.rename("folder.1", "Mine")
        XCTAssertEqual(f.entries(["a", "b", "c", "d"]), ["folder.1", "b", "d"]); XCTAssertEqual(f.folder("folder.1")?.title, "Mine")
        XCTAssertEqual(f.entries(["b", "c", "d"]), ["b", "c", "d"], "a folder with one available member shows it on its own")
        XCTAssertEqual(f.members("folder.1", available: ["c", "a"]), ["a", "c"]); XCTAssertEqual(f.members("folder.9", available: ["a"]), [])
    }
    func testArrangementFollowsFolders() {
        var a = Arrangement(order: ["x", "a", "b", "c"], hidden: ["a"])
        a.put("folder.1", at: "a"); XCTAssertEqual(a.order, ["x", "folder.1", "b", "c"]); XCTAssertEqual(a.hidden, ["folder.1"], "hidden with its place")
        a.put("folder.2", at: "missing"); XCTAssertEqual(a.order, ["x", "folder.1", "b", "c"])
        a.release(["c"], from: "folder.1", dissolved: false); XCTAssertEqual(a.order, ["x", "folder.1", "c", "b"])
        a.release(["a", "b"], from: "folder.1", dissolved: true); XCTAssertEqual(a.order, ["x", "a", "b", "c"]); XCTAssertTrue(a.hidden.isEmpty)
        var empty = Arrangement(); empty.release(["a"], from: "folder.1", dissolved: true); XCTAssertEqual(empty, Arrangement())
    }
    func testHomeFoldersEndToEnd() throws {
        let f = fresh()
        let d = NotchDisplay(feature: f, layout: NotchLayout(screen: Fake.external)); d.widgetSource = { [self] in [w("a"), w("b", .medium), w("c")] }
        f.home = Arrangement(order: ["c", "b", "a"])
        f.stack("a", onto: "b")
        let id = try XCTUnwrap(f.folders.list.first?.id)
        XCTAssertEqual(d.visibleTiles.map(\.id), ["c", id], "folder takes the target's place"); XCTAssertEqual(d.visibleTiles.last?.size, .small)
        XCTAssertNil(d.folderMembers); d.openFolder = id; XCTAssertEqual(d.visibleTiles.map(\.id), ["b", "a"])
        XCTAssertEqual(Settings.load("notch.folders", as: Folders.self), f.folders, "persisted")
        XCTAssertEqual(NotchFeature().folders, f.folders, "read back by a new instance")
        f.unstack("a"); XCTAssertTrue(f.folders.isEmpty); XCTAssertNil(d.folderMembers, "dissolved folder closes")
        XCTAssertEqual(d.visibleTiles.map(\.id), ["c", "b", "a"], "members return where the folder was")
        d.openFolder = nil; f.stack("c", onto: "a"); let g = try XCTUnwrap(f.folders.list.first?.id)
        d.editHome { $0.hidden.insert(g) }; XCTAssertEqual(d.visibleTiles.map(\.id), ["b"])
        f.dissolve(g); XCTAssertEqual(Set(d.visibleTiles.map(\.id)), ["a", "b", "c"], "unstacking shows the members again")
        let h = d.handle(.open); _ = h; d.openFolder = "x"; _ = d.handle(.close); XCTAssertNil(d.openFolder, "closing the notch closes the folder")
    }
    func testQuickLaunchFolders() {
        let q = QuickLaunchFeature(); q.items = []; q.folders = Folders()
        let a = LaunchItem(target: "https://a.com", title: "a"), b = LaunchItem(target: "https://b.com", title: "b"), c = LaunchItem(target: "https://c.com", title: "c")
        q.items = [a, b, c]
        q.stack(c.id.uuidString, onto: a.id.uuidString)
        let fid = q.folders.list[0].id
        XCTAssertEqual(q.entries, [fid, b.id.uuidString]); XCTAssertEqual(q.members(fid).map(\.title), ["a", "c"])
        XCTAssertEqual(Settings.load("quick-launch.folders", as: Folders.self), q.folders)
        q.remove(a.id); XCTAssertEqual(q.items.map(\.title), ["b", "c"]); XCTAssertTrue(q.folders.isEmpty, "removing a member un-stacks")
        XCTAssertEqual(q.entries, [b.id.uuidString, c.id.uuidString])
        q.items = []; q.folders = Folders()
    }

    // MARK: Device connect

    func testAddresses() {
        XCTAssertEqual(BluetoothAddress.normalize("10:b5:88:a5:0a:69"), "10B588A50A69"); XCTAssertEqual(BluetoothAddress.normalize("ac-bc-32-dd-45-61"), "ACBC32DD4561")
        XCTAssertEqual(BluetoothAddress.fromAudioUID("10-B5-88-A5-0A-69:output"), "10B588A50A69")
        for bad in ["", "BuiltInSpeakerDevice", "10:B5:88", "FM7236600A91DRT1U+TEM", "10:B5:88:A5:0A:69:00"] { XCTAssertNil(BluetoothAddress.normalize(bad), bad) }
        XCTAssertNil(BluetoothAddress.fromAudioUID("BuiltInSpeakerDevice"))
    }
    func testProfilerBatteries() {
        let json = #"""
        {"SPBluetoothDataType":[{"controller_properties":{"controller_address":"5C:E9:1E:B1:4C:F8"},
          "device_connected":[
            {"Buds":{"device_address":"10:B5:88:A5:0A:69","device_batteryLevelLeft":"45%","device_batteryLevelRight":"37 %","device_batteryLevelCase":"x","device_minorType":"Headphones"}},
            {"Max":{"device_address":"11:22:33:44:55:66","device_batteryLevelMain":"80%"}},
            {"Mouse":{"device_address":"AC:BC:32:DD:45:61","device_minorType":"Mouse"}},
            {"Broken":{"device_batteryLevelMain":"50%"}},
            {"Odd":{"device_address":"AA:BB:CC:DD:EE:FF","device_batteryLevelMain":"150%"}}],
          "device_not_connected":[{"Old":{"device_address":"99:99:99:99:99:99","device_batteryLevelMain":"5%"}}]}]}
        """#
        let r = DeviceBatteryParser.profiler(Data(json.utf8))
        XCTAssertEqual(r["10B588A50A69"], DeviceBattery(left: 45, right: 37)); XCTAssertEqual(r["112233445566"], DeviceBattery(main: 80))
        XCTAssertEqual(r.count, 2, "no invented values for devices without levels, bad levels or disconnected devices")
        XCTAssertTrue(DeviceBatteryParser.profiler(Data()).isEmpty); XCTAssertTrue(DeviceBatteryParser.profiler(Data(#"{"SPBluetoothDataType":"x"}"#.utf8)).isEmpty)
        XCTAssertEqual(r["10B588A50A69"]?.parts.map(\.0), ["L", "R"])
    }
    func testRegistryBatteries() {
        let r = DeviceBatteryParser.registry(["Product": "Mouse", "BatteryPercent": 71, "DeviceAddress": "ac-bc-32-dd-45-61"])
        XCTAssertEqual(r?.address, "ACBC32DD4561"); XCTAssertEqual(r?.battery, DeviceBattery(main: 71))
        XCTAssertEqual(DeviceBatteryParser.registry(["BatteryPercent": 10, "SerialNumber": "AC:BC:32:DD:45:61"])?.address, "ACBC32DD4561")
        XCTAssertNil(DeviceBatteryParser.registry(["Product": "Keyboard", "SerialNumber": "FM7236600A91DRT1U+TEM", "BatteryPercent": 50]), "internal keyboard has no address")
        XCTAssertNil(DeviceBatteryParser.registry(["DeviceAddress": "ac-bc-32-dd-45-61"])); XCTAssertNil(DeviceBatteryParser.registry(["DeviceAddress": "ac-bc-32-dd-45-61", "BatteryPercent": 101]))
        XCTAssertNil(DeviceBatteryParser.percent(true)); XCTAssertEqual(DeviceBatteryParser.percent(NSNumber(value: 0)), 0)
        XCTAssertEqual(DeviceBattery(left: 5).merged(DeviceBattery(main: 9, left: 7)), DeviceBattery(main: 9, left: 5))
    }
    func testConnectDiffAndActivity() {
        let a = BluetoothAudioDevice(address: "A", name: "AirPods Pro"), b = BluetoothAudioDevice(address: "B", name: "Sony")
        XCTAssertEqual(DeviceBatteryParser.newlyConnected(known: nil, now: [a]), [], "first look is a baseline")
        XCTAssertEqual(DeviceBatteryParser.newlyConnected(known: ["A"], now: [a, b, b]), [b]); XCTAssertEqual(DeviceBatteryParser.newlyConnected(known: ["A", "B"], now: [a]), [])
        XCTAssertEqual(DeviceConnectFeature.icon("Aarav’s AirPods Pro"), "airpodspro"); XCTAssertEqual(DeviceConnectFeature.icon("Sony"), "headphones")
        let x = DeviceConnectFeature.activity(a, DeviceBattery(left: 50, right: 60)); XCTAssertEqual(x.kind, .device); XCTAssertEqual(x.subtitle, "Left 50 percent, Right 60 percent")
        XCTAssertEqual(DeviceConnectFeature.activity(b, nil).subtitle, "", "nothing shown without levels")
        let f = DeviceConnectFeature(); f.connected(b); XCTAssertTrue(LiveActivities.shared.contains(DeviceConnectFeature.activityID)); f.stop(); XCTAssertFalse(LiveActivities.shared.contains(DeviceConnectFeature.activityID))
    }
    func testDeviceConnectStartsAndStopsCleanly() throws {
        let f = DeviceConnectFeature(); try f.start(); f.stop(); try f.start(); f.stop()
        XCTAssertFalse(LiveActivities.shared.contains(DeviceConnectFeature.activityID))
    }
}
