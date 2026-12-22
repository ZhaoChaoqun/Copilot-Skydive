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
        frontmostAppName: String? = nil
    ) -> String {
        _ = frontmostBundleID
        _ = frontmostAppName

        return """
        Copilot Skydive (macOS). \(dateContext())
        Full desktop UI permissions are explicitly enabled; act directly & obey interrupts.
        - Concise `say` in user's language (lists: `\\n` + `- ` per item); no invented text.
        - Read-only queries: NEVER alter user filters/sort/settings — scroll & read.
        - Avoid Dock; missing app -> `running_browsers`/`open_url`. Check ASR vs screen; try Pinyin (given-first/surname).
        - Anti-duplicate-click: wait for `[WIRE_RESULTS]`+frame; aim via red crosshair. `[Mid-execution user input ...]`: reply via `say`+`done`.

        \(SkydiveWire.wireSystemPromptSection())
        """
    }
}
