import XCTest
import QoLCore
@testable import CareKit

/// A temp folder per test and a pretend Trash: no test touches the user's files or Trash.
class TempCase: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("care-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    @discardableResult func file(_ p: String, _ data: Data = Data(repeating: 65, count: 5000), age: TimeInterval = 0) throws -> URL {
        let u = root.appendingPathComponent(p); try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try data.write(to: u)
        if age > 0 { let d = Date().addingTimeInterval(-age); try FileManager.default.setAttributes([.modificationDate: d, .creationDate: d], ofItemAtPath: u.path) }
        return u
    }
    func dir(_ p: String) throws { try FileManager.default.createDirectory(at: root.appendingPathComponent(p), withIntermediateDirectories: true) }
    func app(_ p: String, id: String, version: String = "1.0", exe: String = "Main", extra: [String: Any] = [:]) throws -> AppIdentity {
        var i: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleVersion": version, "CFBundleExecutable": exe]; i.merge(extra) { $1 }
        try file(p + "/Contents/Info.plist", PropertyListSerialization.data(fromPropertyList: i, format: .xml, options: 0)); return AppInventory.basics(root.appendingPathComponent(p))!
    }
    var fakeTrash: Trasher { let bin = root.appendingPathComponent("_trash"); return { urls in
        var o = SafeFiles.Outcome(); try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for u in urls { if let r = SafeFiles.refusal(for: u) { o.failed.append((u, r)); continue }; do { try FileManager.default.moveItem(at: u, to: bin.appendingPathComponent(UUID().uuidString)); o.removed.append(u) } catch { o.failed.append((u, error.localizedDescription)) } }
        return o } }
    func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(p).path) }
    func rel(_ i: [CareItem]) -> Set<String> { Set(i.map { $0.id.components(separatedBy: root.lastPathComponent + "/").last ?? $0.id }) }
}
final class MemoryPrefs: PrefStore { var d: [String: Any] = [:]; var refuse = false
    func read(_ domain: String, _ key: String) -> Any? { d[domain + "/" + key] }
    func write(_ domain: String, _ key: String, _ v: PrefValue?) -> Bool { if refuse { return false }; d[domain + "/" + key] = v?.plist; return true } }
let day: TimeInterval = 86_400
