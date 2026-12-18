import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum DeskKit {
    public static func features() -> [Feature] {
        [
            // Windows
            WindowSnapFeature(), WindowGrabFeature(), WindowSwitcherFeature(), DockPreviewsFeature(), RedQuitsFeature(), FocusGuardFeature(),
            WorkspacesFeature(), WindowPinFeature(), TileAllFeature(), WindowTidyFeature(), FocusFollowsMouseFeature(), AutoHideAppsFeature(), BorderlessFeature(),
            GreenFillFeature(), QuitGuardFeature(), DockClickActionsFeature(), RadialMenuFeature(),
            // Displays and power
            DisplayControlFeature(), DisplayModesFeature(), StayAwakeFeature(), VideoWakeFixFeature(), SleepHooksFeature(), NightTintFeature(),
            AppBrightnessFeature(), XDRBrightnessFeature(), DisplayDisconnectFeature(), TextClarityFeature(), BluetoothSleepFeature(),
            // Dock and menu bar
            MenuBarManagerFeature(), DockTweaksFeature(), DockWidgetsFeature(), QuickBarFeature(), FoldAnimationFeature(), FixedSpaceOrderFeature(),
        ]
    }
}
