import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum FlowKit {
    public static func features() -> [Feature] {
        [LauncherFeature(), ExtensionsFeature(),
         ClipboardFeature(), SnippetsFeature(), PastePlainFeature(), TextToolsFeature(), EmojiFeature(), TranslateFeature(), DictionaryFeature(),
         NotesFeature(), BookmarksFeature(), FocusFeature(), HabitsFeature(), TimeTrackerFeature(), BackgroundRemoverFeature(),
         AIChatFeature(), AIActionsFeature(), AgentFeature(), CodingAgentsFeature(), VoiceFeature(), MCPFeature(), AIStatsFeature(),
         AirDropFeature(), LocalSendFeature(), ObsidianFeature(), ThingsFeature(), RemindersFeature(), PlaneFeature(), LinearFeature(), GitHubFeature(), XcodeBuildsFeature(), SalesFeature()]
    }
}
