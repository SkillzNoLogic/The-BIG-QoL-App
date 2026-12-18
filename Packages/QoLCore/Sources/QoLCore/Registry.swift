import SwiftUI
import Combine

/// Owns every feature, persists which are on, and starts/stops them.
@MainActor
public final class FeatureRegistry: ObservableObject {
    public static let shared = FeatureRegistry()
    @Published public private(set) var features: [Feature] = []
    /// Bumped whenever a feature changes state so that aggregated views refresh.
    @Published public private(set) var revision = 0
    private var byID: [String: Feature] = [:]
    private var bag = Set<AnyCancellable>()
    public init() {}

    public func register(_ new: [Feature]) {
        for f in new {
            guard byID[f.id] == nil else { assertionFailure("Duplicate feature \(f.id)"); continue }
            byID[f.id] = f
            features.append(f)
            f.$state.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.revision += 1 }.store(in: &bag)
        }
    }

    public func feature(_ id: String) -> Feature? { byID[id] }
    public func feature<T: Feature>(_ type: T.Type) -> T? { features.lazy.compactMap { $0 as? T }.first }

    private func key(_ f: Feature) -> String { "feature.\(f.id).enabled" }
    public func isEnabled(_ f: Feature) -> Bool {
        Settings.defaults.object(forKey: key(f)) as? Bool ?? f.info.enabledByDefault
    }

    public func setEnabled(_ f: Feature, _ on: Bool) {
        Settings.defaults.set(on, forKey: key(f))
        on ? activate(f) : deactivate(f)
        objectWillChange.send()
    }

    public func activate(_ f: Feature) {
        guard f.state != .running else { return }
        let missing = f.requiredPermissions.filter { !Permissions.shared.isGranted($0) }
        guard missing.isEmpty else { f.state = .needsPermission(missing); return }
        do { try f.start(); f.state = .running; Log.info("started \(f.id)") }
        catch { f.stop(); f.state = .failed(error.localizedDescription); Log.error("\(f.id): \(error.localizedDescription)") }
    }

    public func deactivate(_ f: Feature) {
        if f.state == .running { f.stop(); Log.info("stopped \(f.id)") }
        f.state = .off
    }

    public func startEnabled() { features.filter(isEnabled).forEach(activate) }
    public func stopAll() { features.forEach(deactivate) }

    /// Retry features waiting for a permission.
    /// Starts features that were waiting for access. Features that failed while a permission was missing
    /// (for example "Could not create an event tap") are retried when that permission has just been granted.
    public func retryWaiting(gained: Set<Permission> = []) {
        for f in features {
            switch f.state {
            case .needsPermission: activate(f)
            case .failed where isEnabled(f) && !gained.isEmpty && !Set(f.requiredPermissions).isDisjoint(with: gained):
                f.state = .off; activate(f)
            default: break
            }
        }
    }

    public var commands: [QoLCommand] {
        features.flatMap { f in f.commands.filter { f.isRunning || $0.availableWhenOff } }
    }
    public var notchWidgets: [NotchWidget] { features.filter(\.isRunning).flatMap(\.notchWidgets) }

    @discardableResult
    public func run(command id: String, fromAutomation: Bool = false) -> Bool {
        guard let c = commands.first(where: { $0.id == id }), !(fromAutomation && c.isDestructive) else { return false }
        c.run(); return true
    }
}
