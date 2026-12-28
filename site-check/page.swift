import SwiftUI
import WebKit

@main struct InApp: App {
    var body: some Scene { WindowGroup { Page().ignoresSafeArea(edges: .bottom) } }
}
struct Page: UIViewRepresentable {
    func makeCoordinator() -> Boss { Boss() }
    func makeUIView(context: Context) -> UIView { context.coordinator.start(); return context.coordinator.holder }
    func updateUIView(_ view: UIView, context: Context) {}
}
@MainActor final class Boss: NSObject, WKNavigationDelegate {
    let page: WKWebView = {
        let how = WKWebViewConfiguration()
        how.allowsInlineMediaPlayback = true
        if CommandLine.arguments.contains("film") { how.mediaTypesRequiringUserActionForPlayback = [] }
        return WKWebView(frame: .zero, configuration: how)
    }()
    let holder = UIView()
    var walked = false, files = 0
    lazy var low = page.bottomAnchor.constraint(equalTo: holder.bottomAnchor)
    func say(_ s: String) { print("APP", s); fflush(stdout) }
    func judge(_ ok: Bool, _ s: String) { say((ok ? "GOOD " : "MISS ") + s) }
    func start() {
        page.navigationDelegate = self
        page.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(page)
        NSLayoutConstraint.activate([page.topAnchor.constraint(equalTo: holder.topAnchor), page.leadingAnchor.constraint(equalTo: holder.leadingAnchor), page.trailingAnchor.constraint(equalTo: holder.trailingAnchor), low])
        let address = CommandLine.arguments.last { $0.hasPrefix("http") } ?? "about:blank"
        page.load(URLRequest(url: URL(string: address)!))
    }
    func webView(_ v: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { say("stopped \(e.localizedDescription)") }
    func webView(_ v: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler d: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let file = a.request.url?.pathExtension == "dmg"
        if file { files += 1; say("the page asked for the .dmg") }
        d(file ? .cancel : .allow)
    }
    func ask(_ code: String) async -> String { ((try? await page.evaluateJavaScript(code)) as? String) ?? "no answer" }
    func rest(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    func shot(_ name: String) async {
        let done = "/private/tmp/site-shots/\(name)"
        say("shot \(name)")
        for _ in 0..<120 where !FileManager.default.fileExists(atPath: done) { await rest(0.25) }
        if !FileManager.default.fileExists(atPath: done) { say("MISS no picture of \(name)") }
    }
    func steps() async {
        _ = await ask(STEPS + ";'ok'")
        let words = await ask("stepLook.words()")
        judge(words == "{\"missing\":[],\"left\":[]}", "the four new headings are there, the old ones are gone \(words)")
        for (size, less) in [("whole", 0.0), ("low", 94.0)] {
            low.constant = -less
            await rest(1.5)
            for step in ["year", "week", "day", "keys"] {
                _ = await ask("stepLook.go('\(step)')")
                await rest(1.5)
                let seen = await ask("stepLook.look('\(step)')")
                judge(seen.contains("\"faults\":[]"), "step \(size) \(seen)")
                await shot("step-\(size)-\(step)")
            }
        }
        low.constant = 0
        await rest(1.5)
    }
    func row() async {
        _ = await ask(ROW + ";'ok'")
        _ = await ask("openRow.show()")
        await rest(1); await shot("row-closed")
        judge(await ask("openRow.press()") == "open", "the row opens")
        await rest(1)
        say("row \(await ask("openRow.facts()"))")
        for number in 1...20 {
            let place = await ask("openRow.go(\(number - 1))")
            await rest(1.5); await shot("row-\(number)")
            say("part \(number) \(place)")
            if place.contains("\"last\":true") { break }
        }
        let end = await ask("openRow.end()")
        judge(end.contains("\"lastInside\":true") && end.contains("\"nextBelow\":true"), "the end of the row is in sight \(end)")
        await rest(1.5); await shot("row-end")
        if await ask("openRow.inside(1)") == "moved" { await rest(1.5); await shot("row-inside-end") }
        let faults = await ask("openRow.faults()")
        judge(faults == "[]", "the opened row has text inside the screen \(faults)")
    }
    func number(_ code: String) async -> Double { Double(await ask("String(\(code))")) ?? -1 }
    func reaches(_ second: Double) async {
        for _ in 0..<100 { if await number("film.m.currentTime") >= second { return }; await rest(0.2) }
    }
    func playFilm() async {
        _ = await ask(FILM + ";'ok'")
        _ = await ask("film.see()"); await rest(3)
        let cover = await ask("film.cover()"); await shot("cover")
        judge(cover.contains("\"rows\":3") && cover.contains("\"clearOfButton\":true") && cover.contains("\"inside\":true"), "the cover's three lines are clear of the button \(cover)")
        _ = await ask("film.start.click();'ok'")
        await reaches(1); let first = await number("film.m.currentTime"); await rest(2)
        let now = await ask("film.state()")
        say("film \(now)")
        judge(await number("film.m.currentTime") > first + 1 && now.contains("\"paused\":false") && now.contains("\"failed\":false") && !now.contains("\"wide\":0,"), "the film starts, and its time moves")
        judge(now.contains("\"muted\":false") && !(now.contains("\"tracks\":0") || now.contains("\"tracks\":null")), "its sound track is there and not muted")
        await reaches(5); await shot("at-0-05")
        for (name, second) in [("One line", 51.07), ("My week", 84.5)] {
            _ = await ask("film.chapter('\(name)').click();'ok'"); await rest(3)
            let at = await number("film.m.currentTime"), paused = await ask("String(film.m.paused)")
            judge(at > second + 0.5 && at < second + 8 && paused == "false", "the chapter \(name) jumps there and plays on, at \(at)")
        }
        _ = await ask("film.captions(true)")
        for (name, second) in [("at-1-04", 64.0), ("at-1-14", 74.0)] {
            _ = await ask("film.to(\(second - 0.6))"); await rest(0.6); await reaches(second)
            say("cue \(name) \(await ask("film.cue()"))")
            _ = await ask("film.m.pause();'ok'"); await rest(1); await shot("\(name)-captions")
            _ = await ask("film.m.play();'ok'")
        }
        _ = await ask("film.to(film.m.duration-2.5);film.m.play();'ok'")
        for _ in 0..<80 { if await ask("String(film.start.hidden)") == "false" { break }; await rest(0.25) }
        await rest(3); let end = await ask("film.state()"); await shot("end")
        judge(end.contains("\"cover\":true") && end.contains("Watch again"), "at the end the cover is back with Watch again \(end)")
    }
    func covers() async {
        _ = await ask(FILM + ";'ok'")
        _ = await ask(COVER + ";'ok'")
        for (name, way) in [("upright", UIInterfaceOrientationMask.portrait), ("sideways", .landscapeRight)] {
            holder.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: way)) { e in print("APP NOTE turning \(e.localizedDescription)") }
            await rest(4)
            _ = await ask("film.see()"); await rest(2)
            let seen = await ask("cover.look()")
            let wide = await ask("String(innerWidth>innerHeight)")
            judge(seen.contains("\"faults\":[]") && wide == (name == "sideways" ? "true" : "false"), "cover \(name) \(seen)")
            await shot("cover-\(name)")
        }
    }
    func ended(within seconds: Double) async -> Bool {
        var gone = 0.0
        while gone < seconds {
            if await ask("String(film.start.hidden)") == "false" { return true }
            await rest(0.5); gone += 0.5
        }
        return false
    }
    func ending() async {
        holder.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        await rest(3)
        _ = await ask("""
        window.seenFilm=[];for(const n of ['playing','pause','waiting','stalled','seeking','seeked','ended','error'])film.m.addEventListener(n,()=>seenFilm.push(n+' '+film.m.currentTime.toFixed(1)));
        film.see();film.start.click();'ok'
        """)
        await reaches(1)
        _ = await ask("film.to(98);'ok'")
        let ranOut = await ended(within: 45)
        await rest(2)
        let end = await ask("film.state()")
        judge(ranOut && end.contains("Watch again"), "the film runs from 98 s to its end, and the cover comes back \(end)")
        say("film events \(await ask("JSON.stringify(seenFilm)"))")
        await shot("ran-out")
        guard ranOut else { return }
        _ = await ask("film.start.click();'ok'")
        await rest(4)
        let again = await number("film.m.currentTime"), paused = await ask("String(film.m.paused)")
        judge(again > 0.5 && again < 10 && paused == "false", "Watch again plays from the start, at \(again)")
        _ = await ask("seenFilm.length=0;film.to(film.m.duration-2.5);'ok'")
        let jumped = await ended(within: 15)
        say("NOTE a jump to 2.5 s before the end: \(jumped ? "ends" : "doesn't end") \(await ask("JSON.stringify(seenFilm)")) \(await ask("film.state()"))")
    }
    func pausing() async {
        _ = await ask(PAUSE + ";'ok'")
        for name in ["step", "question"] {
            judge(await ask("pauseLook.show('\(name)')") == "ok", "\(name) is on the page")
            await rest(1.5)
            if name == "question" {
                judge(await ask("pauseLook.press()") == "open", "the question opens")
                await rest(1)
                _ = await ask("pauseLook.show('question')")
                await rest(1.5)
            }
            let seen = await ask("pauseLook.look('\(name)')")
            await shot(name)
            judge(seen.contains("\"faults\":[]"), "\(name) \(seen)")
        }
    }
    func fold() async {
        _ = await ask(ROW + ";'ok'")
        var place = ""
        for number in 1...6 {
            place = await ask("openRow.fold(\(number - 1))")
            await rest(1.5); await shot("mark-\(number)")
            if place.contains("\"last\":true") || !place.contains("\"open\":true") { break }
        }
        judge(place.contains("\"open\":true") && place.contains("\"ticket\":true") && place.contains("\"outside\":false"), "How do I mark one test? opens and stays inside the screen \(place)")
    }
    func webView(_ v: WKWebView, didFinish n: WKNavigation!) {
        guard !walked else { return }
        walked = true
        Task { @MainActor in
            await rest(4)
            say("facts " + (await ask("""
            JSON.stringify({platform:navigator.platform,touch:navigator.maxTouchPoints,wide:innerWidth,content:document.documentElement.scrollWidth,
            lines:[...document.querySelectorAll('p')].filter(e=>e.checkVisibility()&&/On your (phone|iPad|tablet)/.test(e.innerText)).map(e=>e.innerText),
            files:[...document.querySelectorAll('a')].filter(e=>e.checkVisibility()&&/\\.dmg$/.test(e.href)).length})
            """)))
            judge(await ask("String(document.documentElement.scrollWidth<=innerWidth)") == "true", "no sideways scrolling")
            let lines = await ask("String([...document.querySelectorAll('p')].filter(e=>e.checkVisibility()&&/^On your (phone|iPad)\\?\\s*Open recall-memory.com on your Mac\\.$/.test(e.innerText.trim())).length)")
            judge((Int(lines) ?? 0) >= 1, "the line that points to the Mac is in sight \(lines) times")
            judge(await ask("String([...document.querySelectorAll('a')].filter(e=>e.checkVisibility()&&/\\.dmg$/.test(e.href)).length)") == "0", "no button leads to the file")
            if CommandLine.arguments.contains("pause") { await pausing(); say("end"); return }
            if CommandLine.arguments.contains("cover") { await covers(); await ending(); say("end"); return }
            if CommandLine.arguments.contains("film") { await playFilm(); await fold(); say("end"); return }
            let short = CommandLine.arguments.contains("row")
            if short { await shot("top"); await row(); await fold() }
            if CommandLine.arguments.contains("steps") { await steps(); say("end"); return }
            if !short {
            await shot("top")
            for (name, place) in [("top right", ".top a.get"), ("big", ".hero a.btn.solid")] {
                _ = await ask("scrollTo({top:0,behavior:'instant'});document.querySelector('\(place)').click();'ok'")
                await rest(3)
                judge(await ask("String((b=>b.top>-50&&b.top<innerHeight*.6)(document.querySelector('#install').getBoundingClientRect()))") == "true", "the \(name) button leads to the install part")
            }
            await shot("install")
            UIPasteboard.general.items = []
            say("pressed " + (await ask("(()=>{const b=[...document.querySelectorAll('button')].find(e=>e.checkVisibility()&&e.innerText.trim()==='Copy link');b?.click();return b?'Copy link':'nothing'})()")))
            await rest(2)
            let hasCopy = await ask("String([...document.querySelectorAll('button')].some(e=>/^(Copy link|Link copied)$/.test(e.innerText.trim())))") == "true"
            if hasCopy { judge(UIPasteboard.general.hasStrings, "Copy link copies something") }
            await shot("pressed")
            await steps()
            for (way, person) in [("with the keys in sight", true), ("from the end of the page", false)] {
                _ = await ask(person ? "document.activeElement?.blur();document.querySelector('.optf').scrollIntoView({block:'center',behavior:'instant'});'ok'" : "document.activeElement?.blur();document.querySelector('#install').scrollIntoView({behavior:'instant'});'ok'")
                await rest(2)
                _ = await ask("document.querySelector('.optf').click();'ok'")
                var place = "", last = ""
                for n in 1...30 {
                    await rest(0.5)
                    place = await ask("(()=>{const d=document.querySelector('recall-demo'),b=document.querySelector('#demo').getBoundingClientRect();return (b.top>-300&&b.top<innerHeight*.6?'there':'away')+(document.activeElement===d?', ready to type':', not focused')})()")
                    if place != last { say("keys \(way), after \(Double(n) / 2) s: \(place)"); last = place }
                    if place == "there, ready to type" { break }
                }
                if person { judge(place.hasPrefix("there"), "a tap on the Option F keys leads to the search: \(place)"); await shot("keys") }
            }
            }
            let search = "(()=>{const r=document.querySelector('recall-demo').shadowRoot,q=r.querySelector('.q');q.value='WORD';q.dispatchEvent(new Event('input',{bubbles:true}));return r.querySelector('.lt-count').innerText})()"
            let some = await ask(search.replacingOccurrences(of: "WORD", with: "launch")), none = await ask(search.replacingOccurrences(of: "WORD", with: "zzzzqq"))
            judge(!some.hasPrefix("0 ") && some.contains("moment") && none.hasPrefix("0 "), "the search demo answers: \(some), then \(none)")
            _ = await ask(search.replacingOccurrences(of: "WORD", with: "launch"))
            await shot("search")
            let folds = await ask("(()=>{const all=[...document.querySelectorAll('details')];let n=0;for(const d of all){for(let e=d.parentElement;e;e=e.parentElement)if(e.matches('details'))e.open=true;d.open=false;const h=d.getBoundingClientRect().height,s=d.querySelector('summary');s.click();const up=d.open&&d.getBoundingClientRect().height>h+10;s.click();n+=up&&!d.open}return n+' of '+all.length})()")
            let parts = folds.components(separatedBy: " of ")
            judge(parts.count == 2 && parts[0] == parts[1] && parts[0] != "0", "\(folds) folded parts open and close")
            _ = await ask("(()=>{const d=document.querySelector('details.script');d.open=true;d.scrollIntoView({behavior:'instant'});return 'ok'})()")
            await rest(1); await shot("transcript")
            _ = await ask("scrollTo({top:0,behavior:'instant'});document.querySelector('.hero [data-watch]').click();'ok'")
            await rest(8)
            say("film " + (await ask("(()=>{const m=document.querySelector('video');return JSON.stringify({at:m.currentTime,ready:m.readyState,paused:m.paused,error:m.error?m.error.code:0})})()")))
            await shot("film")
            judge(files == 0, "the page never asked for the file")
            say("end")
        }
    }
}
