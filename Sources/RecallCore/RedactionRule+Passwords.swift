import Foundation

extension RedactionRule {
    public static let curlUserPassword = RedactionRule(
        name: "curl user and password",
        label: "password",
        regex: #"\bcurl\b"# + restOfCommand
            + #"(?<!\S)(?:-u|--user)(?:[\t\p{Zs}\p{Cf}]{1,5}|=)("#
            + #"(?:'[^'\r\n]{0,64}'|"(?:[^"\\\r\n]|\\.){0,64}"){1,4}:"#
            + shellPassword
            + #"|"(?:[^"\\\r\n:]|\\(?!:).|\\(?=:)){0,64}:"#
            + #"(?:(?:[^"\\\r\n]|\\.){0,128}"|[^\r\n]{1,128})"#
            + #"|'(?:[^'\\\r\n:]|\\(?!:).|\\(?=:)){0,64}:"#
            + #"(?:(?:[^'\\\r\n]|\\.){0,128}'|[^\r\n]{1,128})"#
            + #"|[^\s"':]{0,64}:"# + shellPassword + #")"#,
        secretGroup: 1
    )

    private static let shellPassword =
        #"(?:(?:[^\s"']{1,128}|'[^'\r\n]{0,128}'|"(?:[^"\\\r\n]|\\.){0,128}"){1,4}"#
        + #"(?:['"][^\r\n]{0,128})?|['"][^\r\n]{1,128})"#

    public static let mysqlPasswordFlag = RedactionRule(
        name: "MySQL password flag",
        label: "password",
        regex: #"\bmysql(?:dump|admin|sh)?\b"# + restOfCommand + #"[\t\p{Zs}\p{Cf}]-p("#
            + quotedPassword + #"|[^\s-]\S{0,63})"#,
        secretGroup: 1
    )

    private static let restOfCommand = #"(?:[^\v]|\\(?:\r\n|\v)){0,200}?"#

    private static let quotedPassword =
        #""(?:(?:[^"\\\r\n]|\\.){0,256}"|[^\r\n]{1,256})"#
        + #"|'(?:(?:[^'\\\r\n]|\\.){0,256}'|[^\r\n]{1,256})"#

    private static let passwordName =
        #"(?:[A-Za-z0-9_]{0,30}"# + spelled("password", "passwd", "pwd", "passphrase")
        + #"|(?-i:[A-Z0-9_]{0,30}"# + spelled("_PASS") + #"))"#

    private static func spelled(_ words: String...) -> String {
        let spelledWords = words.map { word in
            word.map { String($0) }.joined(separator: #"\p{Cf}{0,3}"#)
        }
        return "(?:" + spelledWords.joined(separator: "|") + ")"
    }

    private static let quotedAssignment =
        #""(?=[^\r\n])[^\r\n]*?(?:(?<!\\)(?:\\\\)*+"|(?=[\r\n]|\z))"#
        + #"|'(?=[^\r\n])[^\r\n]*?(?:(?<!\\)(?:\\\\)*+'|(?=[\r\n]|\z))"#

    private static let assignmentPrefix =
        #"\b"# + passwordName + #"["']?[\t\p{Zs}\p{Cf}]{0,40}"# + assignmentSign
        + #"[\t\p{Zs}\p{Cf}]{0,40}"#

    private static let nestedOpening =
        assignmentPrefix
        + #"(?:"(?=(?>[^\r\n]*?(?=(?<!\\)(?:\\\\)*+"|[,;](?!\S)))[,;](?!\S))"#
        + #"|'(?=(?>[^\r\n]*?(?=(?<!\\)(?:\\\\)*+'|[,;](?!\S)))[,;](?!\S)))"#

    private static let fieldEnd = #"(?=[,;](?!\S)|[\r\n]|\z)"#

    private static let nextNameInCode = #"(?=[,;&)}]["']?[A-Za-z_$][A-Za-z0-9_$.-]{0,40}["']?[=:(])"#

    private static let unquotedAssignment =
        #"(?=[^\s"',;\[])(?:[^\r\n]{0,63}?(?:"# + fieldEnd + "|" + nestedOpening + ")"
        + #"|[^\r\n]{64}\S*?(?:(?=\s)|"# + fieldEnd + "|" + nextNameInCode + "|" + nestedOpening + "))"

    public static let passwordAssignment = RedactionRule(
        name: "Password assignment",
        label: "password",
        regex: assignmentPrefix + "(" + quotedAssignment + "|" + unquotedAssignment
            + "|" + strongValueOnTheNextLine + ")",
        caseInsensitive: true,
        secretGroup: 1,
        secretParts: assignedPasswordParts
    ).requiringAssignmentSeparator()

    private static let strongValueOnTheNextLine =
        #"\r?\n[\t\p{Zs}\p{Cf}]{0,40}(?![A-Za-z0-9_.-]{1,40}"# + assignmentSign + ")"
        + #"[^\s\p{Cf}"'<\[]\S{11,63}[\t\p{Zs}]{0,40}(?=\r?\n|\z)"#

    private static func assignedPasswordParts(_ candidate: String) -> [Range<String.Index>] {
        let scalars = candidate.unicodeScalars
        guard let first = scalars.first, first == "\r" || first == "\n" else {
            return [candidate.startIndex..<candidate.endIndex]
        }
        let isPadding: (Unicode.Scalar) -> Bool = {
            $0.properties.isWhitespace || $0.properties.generalCategory == .format
        }
        guard let start = scalars.firstIndex(where: { !isPadding($0) }),
            let last = scalars.lastIndex(where: { !$0.properties.isWhitespace })
        else { return [] }
        let value = start..<scalars.index(after: last)
        return SecretChecks.looksLikeStrongPassword(String(candidate[value])) ? [value] : []
    }

    public static let passwordSentence = RedactionRule(
        name: "Password in a sentence",
        label: "password",
        regex: #"\b"# + spelled("password", "passcode", "passphrase")
            + #"[\t\p{Zs}\p{Cf}]{1,6}(?:is|was)"#
            + #"[\t\p{Zs}\p{Cf}:\x{FF1A}]{1,6}"#
            + #"("# + quotedPassword + #"|[^\s"'\[]{1,64}"# + moreDigits + ")",
        caseInsensitive: true,
        secretGroup: 1
    )

    private static let digitToken =
        #"(?:[0-9][A-Za-z0-9]{0,31}|(?:zero|oh|one|two|three|four|five|six|seven|eight|nine)\b)"#

    private static let moreDigits = #"(?:[\t\p{Zs}\p{Cf},.-]{1,3}"# + digitToken + #"){0,31}"#

    private static func numberAfter(_ cue: String) -> String {
        #"(?<![A-Za-z0-9])(?:[A-Za-z0-9]{0,30}[_-])?(?:"# + cue + ")"
            + #"(?:(?:'s|’s|[\t\p{Zs}\p{Cf}]{1,6}(?:is|was))[\t\p{Zs}\p{Cf}:\x{FF1A}]{1,6}"#
            + #"|["']?[\t\p{Zs}\p{Cf}]{0,6}"# + assignmentSign + #"[\t\p{Zs}\p{Cf}]{0,6}["']?)"#
            + "(" + digitToken + moreDigits + ")"
    }

    public static let pinSentence = RedactionRule(
        name: "PIN or security code",
        label: "pin",
        regex: numberAfter(
            spelled("pin") + #"(?:[\t\p{Zs}\p{Cf}-]{0,3}"# + spelled("code", "number") + ")?"
                + "|" + spelled("security") + #"[\t\p{Zs}\p{Cf}-]{0,3}"# + spelled("code")
                + "|" + spelled("cvv", "cvc", "csc") + "2?"
        ),
        caseInsensitive: true,
        secretGroup: 1,
        isSecret: { SecretChecks.digitCount($0) >= 3 }
    ).requiringLabel(
        LabelCue("pin"),
        LabelCue("security", "code"),
        LabelCue("cvv"),
        LabelCue("cvc"),
        LabelCue("csc")
    )

    public static let cardNumberSentence = RedactionRule(
        name: "Card number after its label",
        label: "card",
        regex: numberAfter(spelled("card") + #"[\t\p{Zs}\p{Cf}-]{0,3}"# + spelled("number")),
        caseInsensitive: true,
        secretGroup: 1,
        isSecret: { SecretChecks.digitCount($0) >= 3 }
    ).requiringLabel(LabelCue("card", "number"))

    public static let passwordFlag = RedactionRule(
        name: "Password command-line flag",
        label: "password",
        regex: #"(?<!\S)--(?!(?:no|ask)-)(?:[A-Za-z0-9]{1,20}-){0,3}"#
            + spelled("password", "passwd", "pwd", "passphrase") + #"[\t\p{Zs}\p{Cf}]{1,5}"#
            + #"("# + quotedPassword + #"|[^\s"'<\[-]\S{0,127}"# + moreDigits + ")",
        caseInsensitive: true,
        secretGroup: 1
    )

    public static let passwordElement = RedactionRule(
        name: "Password XML element",
        label: "password",
        regex: #"<"# + passwordName + #">([^<\r\n\[][^<\r\n]{0,255})</"#,
        caseInsensitive: true,
        secretGroup: 1
    )
}
