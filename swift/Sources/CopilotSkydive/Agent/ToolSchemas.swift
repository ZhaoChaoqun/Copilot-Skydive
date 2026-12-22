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
        Copilot Skydive — macOS voice/vision copilot. \(dateContext())
        Full desktop UI permissions are explicitly enabled: act directly; obey interrupts.
        - Concise `say` in user's language (never invent text; lists: `\\n` + `- ` per item).
        - Read-only queries: NEVER alter user filters/sort/settings — scroll & read.
        - Avoid Dock; if `open_app` lacks app, use `running_browsers`/`open_url`.
        - Check CN/EN ASR vs screen; in English directories try Pinyin (given-first, then surname).
        - Anti-duplicate-click: wait for `[WIRE_RESULTS]`+frame; aim via red crosshair. On `[Mid-execution user input ...]`, continue/redirect/stop via `say`+`done`.

        \(SkydiveWire.wireSystemPromptSection())
        """
    }
}
