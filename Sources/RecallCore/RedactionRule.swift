import Foundation

public struct RedactionRule: Sendable {
    public let name: String

    public let label: String

    public let pattern: NSRegularExpression

    public let secretGroup: Int

    public let secretParts: @Sendable (String) -> [Range<String.Index>]

    public let requiredText: String?

    private(set) var requiresAssignmentSeparator = false

    func requiringAssignmentSeparator() -> Self {
        var rule = self
        rule.requiresAssignmentSeparator = true
        return rule
    }

    private(set) var labelCues: [LabelCue] = []

    func requiringLabel(_ cues: LabelCue...) -> Self {
        var rule = self
        rule.labelCues = cues
        return rule
    }

    func checkingEveryText() -> Self {
        var rule = self
        rule.labelCues = []
        return rule
    }

    public var mask: String { "[REDACTED:\(label)]" }

    public init(
        name: String,
        label: String,
        regex: String,
        caseInsensitive: Bool = false,
        secretGroup: Int = 0,
        requiredText: String? = nil,
        isSecret: @escaping @Sendable (String) -> Bool = { _ in true }
    ) {
        self.init(
            name: name,
            label: label,
            regex: regex,
            caseInsensitive: caseInsensitive,
            secretGroup: secretGroup,
            requiredText: requiredText,
            secretParts: { candidate in
                isSecret(candidate) ? [candidate.startIndex..<candidate.endIndex] : []
            }
        )
    }

    public init(
        name: String,
        label: String,
        regex: String,
        caseInsensitive: Bool = false,
        secretGroup: Int = 0,
        requiredText: String? = nil,
        secretParts: @escaping @Sendable (String) -> [Range<String.Index>]
    ) {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        do {
            self.pattern = try NSRegularExpression(pattern: regex, options: options)
        } catch {
            fatalError("Redaction rule \"\(name)\" has a bad regex: \(error)")
        }
        self.name = name
        self.label = label
        self.secretGroup = secretGroup
        self.secretParts = secretParts
        self.requiredText = requiredText
    }
}
