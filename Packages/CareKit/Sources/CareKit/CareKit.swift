import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum CareKit {
    public static func features() -> [Feature] {
        [SystemCleaner(), AppUninstaller(), DmgCleaner(), LargeFiles(), DuplicateFinder(), DiskMap(), AutoTidy(), TrashReminder(), JunkFiles(), PrivacyClean(), AppleIntelligence(), SwapCleaner(), MessagingDownloads(),
         StartupManager(), Gatekeeper(), SmoothMacOS(), FinderTweaks(), SystemTweaks(), SystemStats(), FanMonitor(), Batteries(), ProcessManager(), PortManager(), NetworkTools(), BrewUpdates(), AppUpdates(), QuitApps(),
         PermissionsAudit(), USBWatch(), UptimeNudge(), SpotlightControls(), FinderServices()]
    }
}
