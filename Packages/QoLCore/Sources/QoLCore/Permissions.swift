import AppKit
import ApplicationServices
import AVFoundation
import EventKit
import Speech

public enum Permission: String, CaseIterable, Codable, Sendable, Identifiable {
    case accessibility, inputMonitoring, screenRecording, microphone, camera, calendar, reminders, speech, fullDiskAccess
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        case .screenRecording: "Screen Recording"
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .calendar: "Calendars"
        case .reminders: "Reminders"
        case .speech: "Speech Recognition"
        case .fullDiskAccess: "Full Disk Access"
        }
    }
    var pane: String {
        switch self {
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .screenRecording: "Privacy_ScreenCapture"
        case .microphone: "Privacy_Microphone"
        case .camera: "Privacy_Camera"
        case .calendar: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .speech: "Privacy_SpeechRecognition"
        case .fullDiskAccess: "Privacy_AllFiles"
        }
    }
}

@MainActor
public final class Permissions: ObservableObject {
    public static let shared = Permissions()
    @Published public private(set) var revision = 0

    /// Never prompts.
    public func isGranted(_ p: Permission) -> Bool {
        switch p {
        case .accessibility: AXIsProcessTrusted()
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .calendar: EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .reminders: EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        case .speech: SFSpeechRecognizer.authorizationStatus() == .authorized
        case .fullDiskAccess:
            FileManager.default.isReadableFile(atPath: NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db")
        }
    }

    /// Prompts the user. Only call in response to a click.
    public func request(_ p: Permission) {
        guard !Settings.isTesting else { return }
        let done: @Sendable () -> Void = { Task { @MainActor in self.refresh() } }
        switch p {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .inputMonitoring: if !CGRequestListenEventAccess() { openSettings(p) }
        case .screenRecording: if !CGRequestScreenCaptureAccess() { openSettings(p) }
        case .microphone: ask(AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined, p) { AVCaptureDevice.requestAccess(for: .audio) { _ in done() } }
        case .camera: ask(AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined, p) { AVCaptureDevice.requestAccess(for: .video) { _ in done() } }
        case .calendar: ask(EKEventStore.authorizationStatus(for: .event) != .denied, p) { EKEventStore().requestFullAccessToEvents { _, _ in done() } }
        case .reminders: ask(EKEventStore.authorizationStatus(for: .reminder) != .denied, p) { EKEventStore().requestFullAccessToReminders { _, _ in done() } }
        case .speech: ask(SFSpeechRecognizer.authorizationStatus() == .notDetermined, p) { SFSpeechRecognizer.requestAuthorization { _ in done() } }
        case .fullDiskAccess: openSettings(p)
        }
    }
    private func ask(_ canAsk: Bool, _ p: Permission, _ go: () -> Void) { canAsk ? go() : openSettings(p) }

    public func openSettings(_ p: Permission) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p.pane)")!)
    }
    /// Called when the app becomes active and by a slow poll while anything is waiting.
    public func refresh() { revision += 1; FeatureRegistry.shared.retryWaiting() }
}
