import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum FlowKit {
    public static func features() -> [Feature] {
        [LauncherFeature(), ExtensionsFeature(),
         ClipboardFeature(), CleanURLFeature(), SnippetsFeature(), PastePlainFeature(), TextToolsFeature(), EmojiFeature(), TranslateFeature(), DictionaryFeature(),
         NotesFeature(), FinderShortcutsFeature(), BookmarksFeature(), FocusFeature(), HabitsFeature(), TimeTrackerFeature(), BackgroundRemoverFeature(), MediaToolsFeature(),
         AIChatFeature(), AIActionsFeature(), AgentFeature(), CodingAgentsFeature(), VoiceFeature(), MCPFeature(), AIStatsFeature(),
         AirDropFeature(), LocalSendFeature(), ObsidianFeature(), ThingsFeature(), RemindersFeature(), PlaneFeature(), LinearFeature(), GitHubFeature(), XcodeBuildsFeature(), SalesFeature()]
    }
}
