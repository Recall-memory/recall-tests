import Foundation
import Testing

@testable import RecallCore

private let gated = Redactor()
private let ungated = Redactor(rules: RedactionRule.builtIn.map { $0.checkingEveryText() })
private let pinCues = RedactionRule.pinSentence.labelCues
private let cardCues = RedactionRule.cardNumberSentence.labelCues

private let labels = [
    "pin", "PIN", "Pin code", "pin-number", "security code", "Security\u{3000}\u{3000}\u{3000}Code",
    "SECURITY-CODE", "securitycode", "cvv", "CVV2", "cvc", "csc", "card number", "Card-Number",
    "CARDNUMBER", "card \u{00A0}-number", "my_pin", "user-cvv", "\u{E9}pin", "typing", "opinion",
    "scorecard number", "discard", "card", "security", "p\u{200B}in", "ca\u{00AD}rd number",
    "\u{17F}ecurity code", "c\u{17F}c", "\u{FF50}\u{FF49}\u{FF4E}", "pi\u{0301}n", "\u{212A}pin",
    "card\u{200B}\u{2060}\u{FEFF}number", "\u{1F600}pin", "\u{4E2D}cvc", "\u{FB06}pin", "3pin",
]
private let joins = [
    " is ", " was: ", ": ", "=", " = ", "'s ", "\u{2019}s ", "\u{FF1A}", "\u{FF1D}", " \u{200B}is ",
    "\": \"", " ", "", " is\u{FF1A} ", "\n", " IS ", " i\u{17F} ",
]
private let values = [
    "1234", "4 8 2 9", "four two one nine", "zero-one-two", "12", "4242 4242 4242 4242", "9a8b7c",
    "none", "", "one, 2, 3", "\u{FF11}\u{FF12}\u{FF13}",
]
private let fillers = [
    "the meeting notes", "\n", " ", "\u{201C}quoted\u{201D}", "caf\u{E9} \u{1F600}", "/", "_", "-",
    "x", "7", "\u{200D}", "stra\u{DF}e", "\u{FFFC}", "\u{416}\u{44F}", "password: hunter2go",
]

@Test func skippingAMaskingRuleNeverChangesTheResult() {
    var random = SeededGenerator(seed: 0x5EED_CAFE)
    var masked = 0
    var skipped = 0
    for _ in 0..<12_000 {
        var text = ""
        for _ in 0..<Int.random(in: 1...3, using: &random) {
            text += fillers.randomElement(using: &random) ?? ""
            text += labels.randomElement(using: &random) ?? ""
            text += joins.randomElement(using: &random) ?? ""
            text += values.randomElement(using: &random) ?? ""
        }
        let expected = ungated.redactCollectingSecrets(text)
        let found = gated.redactCollectingSecrets(text)
        #expect(found.text == expected.text, "\(text.debugDescription)")
        #expect(found.secrets == expected.secrets, "\(text.debugDescription)")
        if expected.text.contains(":pin]") || expected.text.contains(":card]") { masked += 1 }
        if !LabelCue.mayAppear(pinCues, in: text) || !LabelCue.mayAppear(cardCues, in: text) {
            skipped += 1
        }
    }
    #expect(masked > 1_000)
    #expect(skipped > 1_000)
}

@Test func everyLabelAndValueIsMaskedAsBefore() {
    for label in labels {
        for join in joins {
            for value in values {
                let text = "note " + label + join + value + " end"
                #expect(gated.redact(text) == ungated.redact(text), "\(text.debugDescription)")
            }
        }
    }
}

@Test func ordinaryTextSkipsTheLabelRules() {
    let text = "Typing notes about shopping, opinions and scorecards \u{2014} caf\u{E9} \u{1F600}"
    #expect(!LabelCue.mayAppear(pinCues, in: text))
    #expect(!LabelCue.mayAppear(cardCues, in: text))
    #expect(!LabelCue.mayAppear(pinCues, in: ""))
}

@Test(arguments: ["\u{200B}", "\u{00AD}", "\u{17F}", "\u{212A}", "\u{FB06}", "\u{DF}", "\u{0301}"])
func unusualCharactersAlwaysRunTheLabelRules(character: String) {
    #expect(LabelCue.mayAppear(pinCues, in: "ordinary text " + character))
    #expect(LabelCue.mayAppear(cardCues, in: character + " ordinary text"))
}

@Test func plainCharactersCannotStandInForALetterOrHideInsideAWord() throws {
    var plain = String.UnicodeScalarView()
    for value in UInt32(0x80)...0x10FFFF where LabelCue.isPlain(value) {
        let scalar = try #require(Unicode.Scalar(value))
        #expect(scalar.properties.generalCategory != .format, "\(String(value, radix: 16))")
        plain.append(scalar)
    }
    let text = String(plain)
    let letters = try NSRegularExpression(pattern: "[a-z0-9]", options: [.caseInsensitive])
    let whole = NSRange(location: 0, length: (text as NSString).length)
    #expect(letters.firstMatch(in: text, range: whole) == nil)
    #expect(plain.count > 30_000)
    for word in ["pin", "security", "code", "cvv", "cvc", "csc", "card", "number"] {
        let letters = Array(word)
        for length in 1...3 {
            for start in 0...(letters.count - length) {
                let part = String(letters[start..<(start + length)])
                let one = try NSRegularExpression(pattern: part, options: [.caseInsensitive])
                #expect(one.firstMatch(in: text, range: whole) == nil, "\(part)")
            }
        }
    }
}

@Test func onlyTheTwoSlowLabelRulesCanBeSkipped() {
    let names = RedactionRule.builtIn.filter { !$0.labelCues.isEmpty }.map(\.name)
    #expect(names == ["PIN or security code", "Card number after its label"])
}
