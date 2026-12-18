import QoLCore

/// Every feature this module contributes to the app.
@MainActor public enum InputKit {
    public static func features() -> [Feature] {
        [
            ScrollReverser(), SmoothScroll(), Gestures(), MouseGestures(), MouseButtons(), MiddleClick(), HotCorners(), AppHotkeys(), HyperKey(),
            ClickFilter(), KeyDebounce(), EdgeGestures(),
            MouseAccel(), CursorRing(), Magnifier(), KeyOverlay(), KeySounds(), CleaningMode(), ContextMenu(), AutoClicker(), Jiggler(),
            AppVolume(), AudioSwitcher(), MicMute(), DynamicSound(), MusicBlocker(),
            InstantScreenshots(), ScreenshotTool(), ScreenRecorder(), OCRGrab(), ColorPickerTool(), PixelRuler(),
        ]
    }
}
