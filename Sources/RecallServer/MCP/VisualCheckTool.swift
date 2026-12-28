import Foundation

enum VisualCheckTool {
    static let name = "check_screen_image_access"

    static let definition: JSONValue = .object([
        "name": .string(name),
        "description": .string(
            "Use when the user asks to check Recall image access. "
                + "Checks that this session can receive and read images from Recall with a generated "
                + "test card. The card never shows a screen recording. Call with no arguments to "
                + "get the card, then call again with answer set to the six digits drawn on it. "
                + "Read the digits yourself and never ask the user for them. A confirmed check "
                + "doesn’t show that a recording exists for any time."
        ),
        "inputSchema": .object([
            "type": "object",
            "properties": .object([
                "answer": .object([
                    "type": "string",
                    "pattern": "^[0-9]{6}$",
                    "description": "The six digits drawn on this session’s latest test card.",
                ])
            ]),
            "required": .array([]),
            "additionalProperties": .bool(false),
        ]),
        "annotations": .object([
            "readOnlyHint": .bool(false),
            "destructiveHint": .bool(false),
            "idempotentHint": .bool(false),
            "openWorldHint": .bool(false),
        ]),
    ])

    static let cardNote =
        "Generated test card, not a screen image. Read the six digits drawn on it and call "
        + "check_screen_image_access with answer set to them within 2 minutes. Do not ask the "
        + "user to read it."

    static let confirmedNote =
        "Confirmed. This session received and read a generated test card. It doesn’t show that "
        + "a recording exists for any time."

    static let mismatchNote =
        "Not confirmed. The answer doesn’t match the card. Call check_screen_image_access with "
        + "no arguments for a new card."

    static let noCardNote =
        "Not confirmed. This session has no active test card. Call check_screen_image_access "
        + "with no arguments for a new card."

    static let reviewNote =
        "Full image access is off for this app. Each real screen image waits for the user’s "
        + "review in Recall. No test card was sent."

    static let unavailableNote =
        "Unavailable. No test card was sent. The user can check the session in Recall under "
        + "Settings → AI Apps on This Mac → Manage."

    static func call(arguments: [String: JSONValue], channel: VisualChannel) -> VisualTool.Reply {
        let gate = channel.gate
        let connection = channel.connection
        guard arguments.keys.allSatisfy({ $0 == "answer" }) else {
            return failure("Pass no arguments for a card, or answer alone.")
        }
        if let given = arguments["answer"] {
            guard let answer = given.stringValue, answer.count == VisualCheckCard.length,
                answer.allSatisfy({ ("0"..."9").contains($0) })
            else { return failure("answer must be the six digits drawn on the card.") }
            switch gate.answerCheck(answer, on: connection) {
            case .confirmed: return status("confirmed", confirmedNote)
            case .mismatched: return status("not_confirmed", mismatchNote)
            case .noCard: return status("no_card", noCardNote)
            }
        }
        let code = VisualCheckCard.code()
        switch gate.issueCheck(code, on: connection) {
        case .review:
            return status("review_required", reviewNote)
        case .unavailable:
            return status("unavailable", unavailableNote)
        case .issued:
            guard let png = VisualCheckCard.png(code) else {
                gate.dropCheck(on: connection)
                return status("unavailable", unavailableNote)
            }
            let note = JSONValue.object([
                "kind": "image_check_card",
                "note": .string(cardNote),
            ])
            let encoded = (try? ServerJSON.encoder.encode(note)) ?? Data()
            let content: [JSONValue] = [
                .object(["type": "text", "text": .string(String(decoding: encoded, as: UTF8.self))]
                ),
                .object([
                    "type": "image",
                    "data": .string(png.base64EncodedString()),
                    "mimeType": .string(VisualCheckCard.mimeType),
                ]),
            ]
            return VisualTool.Reply(
                result: .object(["content": .array(content)]),
                contextBytes: encoded.count + VisualCheckCard.width * VisualCheckCard.height * 4
                    / 750
            )
        }
    }

    private static func status(_ status: String, _ note: String) -> VisualTool.Reply {
        let value = JSONValue.object([
            "kind": "image_check",
            "status": .string(status),
            "note": .string(note),
        ])
        let encoded = (try? ServerJSON.encoder.encode(value)) ?? Data(note.utf8)
        let text = String(decoding: encoded, as: UTF8.self)
        return VisualTool.Reply(result: MCPTools.content(text), contextBytes: encoded.count)
    }

    private static func failure(_ message: String) -> VisualTool.Reply {
        VisualTool.Reply(result: MCPTools.errorResult(message), contextBytes: message.utf8.count)
    }
}
