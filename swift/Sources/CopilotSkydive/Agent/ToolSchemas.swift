import Foundation

public enum ToolSchemas {
    public static func dateContext() -> String {
        let now = Date()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd (EEEE) zzz"
        return "Current local date: \(df.string(from: now))."
    }

    public static func systemPrompt(
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        cursorSpeedPreset: CursorSpeedPreset = CursorSpeedPreset.loadSaved()
    ) -> String {
        _ = frontmostBundleID
        _ = frontmostAppName

        return """
        Copilot Skydive (macOS). \(dateContext())
        Full desktop UI permissions are explicitly enabled; act directly & obey interrupts.
        - Concise `say` in user's language (lists: `\\n` + `- ` per item); no invented text.
        - Read-only queries: NEVER alter user filters/sort/settings — scroll & read.
        - Avoid Dock; missing app -> `running_browsers`/`open_url`. Check ASR/screen; Pinyin (given/surname) or surname/partial in dropdown/recent chats.
        - Anti-duplicate-click: wait `[WIRE_RESULTS]`+frame; aim red crosshair. `[Mid-execution user input ...]`: `say`+`done`.

        \(SkydiveWire.wireSystemPromptSection(cursorSpeedPreset: cursorSpeedPreset))
        """
    }
}
