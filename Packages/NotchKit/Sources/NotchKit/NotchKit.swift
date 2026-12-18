import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum NotchKit {
    public static func features() -> [Feature] {
        [NotchFeature(), NowPlayingFeature(), LyricsFeature(), FloatingPlayerFeature(), NotchHUDFeature(), FileShelfFeature(),
         CalendarFeature(), RemindersFeature(), MeetingControlsFeature(), NotchNotificationsFeature(),
         PomodoroFeature(), TimersFeature(), MeditationFeature(), BreakRemindersFeature(),
         WeatherFeature(), StocksFeature(), CameraMirrorFeature(), TeleprompterFeature(),
         NotchPetFeature(), QuickNoteFeature(), NotchTerminalFeature(),
         CountdownsFeature(), WorldClockFeature(), YearProgressFeature(),
         QuickLaunchFeature(), QuickTogglesFeature(), FringeFeature(), BatteryLiveFeature(), DeviceConnectFeature()]
    }
}
