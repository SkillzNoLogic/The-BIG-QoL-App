import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum CareKit {
    public static func features() -> [Feature] {
        [SystemCleaner(), AppUninstaller(), DmgCleaner(), LargeFiles(), DuplicateFinder(), DiskMap(), AutoTidy(), TrashReminder(), JunkFiles(), PrivacyClean(), AppleIntelligence(), SwapCleaner(),
         StartupManager(), Gatekeeper(), SmoothMacOS(), FinderTweaks(), SystemTweaks(), SystemStats(), FanMonitor(), Batteries(), ProcessManager(), PortManager(), NetworkTools(), BrewUpdates(), AppUpdates(),
         PermissionsAudit(), USBWatch(), UptimeNudge(), SpotlightControls(), FinderServices()]
    }
}
