import AgentKit

/// AI Studio's own tools, offered to every agent unless its profile names a narrower set.
public enum BuiltinTools {
    public static func all() -> [any Tool] {
        [
            ReadFileTool(),
            ListFilesTool(),
            SpotlightSearchTool(),
            ShellTool(),
            ReadClipboardTool(),
            WriteClipboardTool(),
            ScreenshotTool(),
            OpenTool()
        ] + CalendarTools().all
    }
}
