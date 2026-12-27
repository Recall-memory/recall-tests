public enum OutgoingText {
    public static func shown(_ text: String) -> String {
        MCPTools.outgoing(text)
    }

    public static func snippet(_ text: String) -> String {
        MCPTools.outgoingSnippet(text)
    }

    public static func excerpt(
        replacing snippet: String,
        of text: String,
        title: String,
        url: String?,
        for query: String,
        length: Int
    ) -> String? {
        PageExcerpt(query: query, length: length)
            .replacement(for: snippet, text: text, title: title, url: url)
    }
}
