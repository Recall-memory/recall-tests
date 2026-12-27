import Foundation
import RecallCore

enum FeedbackPage {
    static let unknowns = [
        "Input events are not recorded, so a click, a key press or a scroll cannot be shown.",
        "Intent, cause and outcome are not recorded. Anything about them is a guess.",
        "Speech and screen are separate records. Being close in time does not link them.",
        "Only the samples shown were read. The screen may have changed between them.",
    ]

    static func html(_ review: FeedbackReview) -> String {
        let selection = review.selection
        return """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
            <meta name="referrer" content="no-referrer">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Feedback preview</title>
            <style>\(style)</style></head><body>
            <header><strong>Local preview</strong><span>Read from this Mac · Nothing sent</span></header>
            <h1>Feedback at \(escape(UTCInstant.text(selection.at)))</h1>
            <p>Selection \(escape(UTCInstant.text(selection.from))) to \(escape(UTCInstant.text(selection.until))) UTC · end excluded · mark at +\(seconds(selection.offset(selection.at))) s</p>
            <h2>Observed speech</h2>
            <div class=tracks>\(review.tracks.map { track($0, selection) }.joined())</div>
            <h2>Observed screen</h2>
            \(screen(review.screen, selection))
            <h2>Not established</h2>
            <ul>\(unknowns.map { "<li>\(escape($0))</li>" }.joined())</ul>
            <footer>Static copy of local records · A later delete does not change this file</footer>
            </body></html>
            """
    }

    static func track(_ track: SpeechTrack, _ selection: FeedbackSelection) -> String {
        let name = track.stream == .mic ? "Microphone" : "System audio"
        let rows = track.spans.map { span -> String in
            switch span {
            case .gap(let interval):
                return "<p class=gap>\(range(interval, selection)) · No saved audio</p>"
            case .clip(let id, let recorded, let shown, let lines):
                let body =
                    lines.isEmpty
                    ? "<p class=gap>No speech transcribed in this part of the clip</p>"
                    : lines.map { line($0, selection) }.joined()
                return """
                    <div class=clip><b>Clip \(id)</b>
                    <small>\(range(shown, selection)) · clip offset +\(seconds(shown.start.timeIntervalSince(recorded.start))) s</small>
                    \(body)</div>
                    """
            }
        }.joined()
        let loose = track.unlinked.map { line($0, selection) }.joined()
        return "<section><h3>\(name)</h3>\(rows)\(loose)</section>"
    }

    static func line(_ line: SpeechLine, _ selection: FeedbackSelection) -> String {
        switch line.text {
        case .failure(let reason):
            return
                "<p class=gap>\(range(line.interval, selection)) · Transcript withheld: \(escape(reason.line))</p>"
        case .success(let words):
            let speaker = line.speaker.map { " · \(escape($0))" } ?? ""
            return """
                <blockquote>\(escape(words))</blockquote>
                <small>\(range(line.interval, selection))\(speaker)</small>
                """
        }
    }

    static func screen(_ evidence: ScreenEvidence, _ selection: FeedbackSelection) -> String {
        switch evidence {
        case .notRequested:
            return "<p>Screen samples were not requested. This preview holds no images.</p>"
        case .withheld(let reason):
            return
                "<p>Screen samples withheld: \(escape(reason.line)). This preview holds no images.</p>"
        case .incomplete(let problems):
            let items = ScreenPhase.allCases.map { phase in
                let status = problems[phase].map { escape($0.line) } ?? "allowed, not shown"
                return "<li>\(phase.rawValue) · \(status)</li>"
            }.joined()
            return "<p>Incomplete sequence. All images withheld.</p><ul>\(items)</ul>"
        case .samples(let samples):
            let figures = samples.map { sample in
                let lag = selection.at.timeIntervalSince(sample.capturedAt)
                let gap = sample.phase == .during ? " · \(seconds(lag)) s before the mark" : ""
                return """
                    <figure><b>\(sample.phase.rawValue) · +\(seconds(selection.offset(sample.capturedAt))) s\(gap)</b>
                    <img alt="\(sample.phase.rawValue) screen sample" src="data:image/png;base64,\(sample.png.base64EncodedString())">
                    <small>\(escape(UTCInstant.text(sample.capturedAt))) · Display \(sample.displayID) · Frame \(sample.frameID) · Front app \(escape(sample.appName))</small></figure>
                    """
            }.joined()
            return """
                <div class=frames>\(figures)</div>
                <p>These are the recorded frames nearest each point. No change between them is claimed.</p>
                """
        }
    }

    static func range(_ interval: DateInterval, _ selection: FeedbackSelection) -> String {
        "+\(seconds(selection.offset(interval.start)))–+\(seconds(selection.offset(interval.end))) s"
    }

    static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.3f", value)
    }

    static func escape(_ text: String) -> String {
        var escaped = ""
        for character in text.unicodeScalars {
            switch character {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&#39;"
            default: escaped.unicodeScalars.append(character)
            }
        }
        return escaped
    }

    static let style = """
        *{box-sizing:border-box}
        body{background:#f4f5f7;color:#192437;margin:auto;max-width:1040px;padding:24px 16px;font:15px/1.45 -apple-system,system-ui,sans-serif;font-variant-numeric:tabular-nums}
        header,footer{display:flex;justify-content:space-between;gap:12px;flex-wrap:wrap}
        header,small,p,footer,li{color:#526075;font-size:13px}
        header strong{color:#046653;background:#def1ec;padding:4px 10px;border-radius:12px}
        h1{margin:18px 0 3px;font-size:26px}h2{font-size:16px;margin:22px 0 9px}
        h3,p,blockquote,figure{margin:0}h3{font-size:15px}
        .tracks,.frames{display:grid;grid-template-columns:1fr 1fr;gap:12px}
        .frames{grid-template-columns:repeat(3,1fr);margin-bottom:8px}
        section,figure{border:1px solid #dee2e9;background:#fff;border-radius:14px;padding:14px 18px}
        img{display:block;width:100%;border-radius:8px;margin:10px 0}
        .clip,.gap{padding:7px 0 0;margin-top:7px;border-top:1px solid #e9edf1}
        b{font-size:13px}small{display:block}blockquote{font-size:16px;padding:5px 0}
        footer{margin-top:22px;border-top:1px solid #d5dae3;padding-top:12px}
        @media(max-width:690px){.tracks,.frames{grid-template-columns:1fr}}
        """
}
