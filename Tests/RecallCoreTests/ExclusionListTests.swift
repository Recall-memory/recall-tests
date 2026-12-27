import Testing

@testable import RecallCore

private let list = ExclusionList(
    bundleIDs: ["com.1password.1password"],
    hosts: ["bank.com"],
    privateWindowMarkers: ["Private Browsing", "Incognito"]
)

private func reason(url: String?, in exclusions: ExclusionList = list) -> ExclusionReason? {
    exclusions.exclusionReason(bundleID: "com.apple.Safari", windowTitle: "Page", url: url)
}

@Test func excludesListedApp() {
    #expect(list.excludesApp(bundleID: "com.1password.1password"))
    #expect(!list.excludesApp(bundleID: "com.apple.Safari"))
}

@Test func appMatchingIgnoresCase() {
    #expect(list.excludesApp(bundleID: "COM.1Password.1PASSWORD"))
    let mixedCase = ExclusionList(
        bundleIDs: ["com.Example.Vault"],
        hosts: [],
        privateWindowMarkers: []
    )
    #expect(mixedCase.excludesApp(bundleID: "com.example.vault"))
}

@Test func excludedBrowserAlsoExcludesItsWebApps() {
    let browser = ExclusionList(
        bundleIDs: ["com.google.Chrome", "com.apple.Safari"],
        hosts: [],
        privateWindowMarkers: []
    )
    #expect(browser.excludesApp(bundleID: "com.google.Chrome.app.abcdef"))
    #expect(browser.excludesApp(bundleID: "COM.GOOGLE.CHROME.APP.abcdef"))
    #expect(browser.excludesApp(bundleID: "com.apple.Safari.WebApp.1234-ABCD"))
    #expect(!browser.excludesApp(bundleID: "com.google.Chromeapp"))
    #expect(!browser.excludesApp(bundleID: "com.google.Chrome.helper"))
    #expect(!browser.excludesApp(bundleID: "com.google.Chrome.apps.abcdef"))
}

@Test func appsOnRecallsOwnListCoverTheirHelpers() {
    let defaults = ExclusionList.defaults
    for bundleID in defaults.effectiveBundleIDs {
        #expect(defaults.excludesApp(bundleID: bundleID + ".helper"), "\(bundleID)")
        #expect(defaults.excludesApp(bundleID: bundleID.uppercased() + ".Helper.Agent"))
        #expect(!defaults.excludesApp(bundleID: "x" + bundleID), "\(bundleID)")
    }
    #expect(defaults.excludesApp(bundleID: "com.apple.Passwords.MenuBarExtra"))
    #expect(!defaults.excludesApp(bundleID: "com.apple.PasswordsHelper"))
    #expect(!defaults.excludesApp(bundleID: "com.apple"))
}

@Test func appsAPersonAddsDoNotCoverTheirHelpers() {
    var added = ExclusionList.defaults
    added.bundleIDs.formUnion(["com.google.Chrome", "com.example.Vault"])
    #expect(added.excludesApp(bundleID: "com.google.Chrome"))
    #expect(!added.excludesApp(bundleID: "com.google.Chrome.canary"))
    #expect(!added.excludesApp(bundleID: "com.google.Chrome.helper"))
    #expect(!added.excludesApp(bundleID: "com.example.Vault.helper"))
}

@Test func excludesHostAndItsSubdomains() {
    #expect(reason(url: "https://bank.com/login") == .blockedHost("bank.com"))
    #expect(reason(url: "https://www.bank.com/accounts") == .blockedHost("bank.com"))
    #expect(reason(url: "https://WWW.BANK.COM") == .blockedHost("bank.com"))
}

@Test func hostWithTrailingDotIsStillExcluded() {
    #expect(reason(url: "https://bank.com./login") == .blockedHost("bank.com"))
    #expect(reason(url: "https://www.bank.com../x") == .blockedHost("bank.com"))
    let dotted = ExclusionList(bundleIDs: [], hosts: ["bank.com."], privateWindowMarkers: [])
    #expect(reason(url: "https://bank.com/", in: dotted) == .blockedHost("bank.com."))
}

@Test func doesNotExcludeLookAlikeHosts() {
    #expect(reason(url: "https://notbank.com") == nil)
    #expect(reason(url: "https://bank.com.example.org") == nil)
}

@Test func missingOrBrokenURLIsNotExcludedByTheHostList() {
    #expect(reason(url: nil) == nil)
    #expect(reason(url: "not a url") == nil)
}

@Test func detectsPrivateWindowIgnoringCase() {
    #expect(list.isPrivateWindow(title: "New Tab - Mozilla Firefox private browsing"))
    #expect(list.isPrivateWindow(title: "Google - Incognito"))
    #expect(!list.isPrivateWindow(title: "Inbox - Mail"))
}

@Test func reasonNamesTheRuleThatMatched() {
    #expect(
        list.exclusionReason(bundleID: "com.1password.1password", windowTitle: "", url: nil)
            == .blockedApp(bundleID: "com.1password.1password")
    )
    #expect(
        list.exclusionReason(bundleID: "com.google.Chrome", windowTitle: "Incognito", url: nil)
            == .privateWindow
    )
    #expect(
        list.exclusionReason(
            bundleID: "com.google.Chrome",
            windowTitle: "Accounts",
            url: "https://secure.bank.com/accounts"
        ) == .blockedHost("bank.com")
    )
}

@Test func reasonIsNilForOrdinaryMoment() {
    #expect(reason(url: "https://swift.org") == nil)
}

@Test func blockedAppWinsOverOtherRules() {
    let reason = list.exclusionReason(
        bundleID: "com.1password.1password",
        windowTitle: "Incognito",
        url: "https://bank.com"
    )
    #expect(reason == .blockedApp(bundleID: "com.1password.1password"))
}

@Test func defaultsBlockCommonPasswordManagersAndAuthenticators() {
    let passwordManagers = [
        "com.1password.1password",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "com.apple.Passwords",
        "com.lastpass.LastPass",
        "org.keepassxc.keepassxc",
        "com.markmcguill.strongbox",
        "com.markmcguill.strongbox.pro",
        "com.markmcguill.strongbox.mac",
        "com.markmcguill.strongbox.mac.pro",
        "com.keepassium.ios",
        "com.keepassium.ios.pro",
        "com.keepassium.intune",
        "com.nordsec.nordpass",
        "com.sibersystems.RoboFormMac",
        "com.SiberSystems.RoboForm",
        "com.authy.authy-mac",
        "com.agilebits.onepassword7",
        "com.dashlane.dashlanephonefinal",
        "com.hicknhacksoftware.MacPass",
        "com.keepersecurity.passwordmanager",
        "in.sinew.Enpass-Desktop",
        "me.proton.pass.electron",
    ]
    for bundleID in passwordManagers {
        #expect(ExclusionList.defaults.excludesApp(bundleID: bundleID))
    }
}

@Test func defaultsBlockStarterBankAndHealthSites() {
    let defaults = ExclusionList.defaults
    #expect(
        reason(url: "https://secure.chase.com/web/auth", in: defaults) == .blockedHost("chase.com")
    )
    #expect(reason(url: "https://healthy.kp.org/", in: defaults) == .blockedHost("kp.org"))
    #expect(reason(url: "https://github.com", in: defaults) == nil)
}

@Test(arguments: [
    ("https://my.1password.com/vaults", "1password.com"),
    ("https://acme.1password.eu/signin", "1password.eu"),
    ("https://acme.1password.ca/signin", "1password.ca"),
    ("https://vault.bitwarden.com/#/vault", "vault.bitwarden.com"),
    ("https://vault.bitwarden.eu/#/vault", "vault.bitwarden.eu"),
    ("https://lastpass.com/vault/", "lastpass.com"),
    ("https://lastpass.eu/vault/", "lastpass.eu"),
    ("https://passwords.google.com/", "passwords.google.com"),
    ("https://app.dashlane.com/passwords", "app.dashlane.com"),
    ("https://keepersecurity.com/vault/", "keepersecurity.com"),
    ("https://keepersecurity.com.au/vault/", "keepersecurity.com.au"),
    ("https://keepersecurity.eu/vault/", "keepersecurity.eu"),
    ("https://keepersecurity.ca/vault/", "keepersecurity.ca"),
    ("https://keepersecurity.jp/vault/", "keepersecurity.jp"),
    ("https://govcloud.keepersecurity.us/vault/", "keepersecurity.us"),
    ("https://pass.proton.me/u/0", "pass.proton.me"),
])
func defaultsBlockPasswordManagerWebVault(url: String, entry: String) {
    #expect(reason(url: url, in: .defaults) == .blockedHost(entry))
}

@Test func defaultsKeepOtherPagesOfPasswordManagerSites() {
    #expect(reason(url: "https://bitwarden.com/pricing/", in: .defaults) == nil)
    #expect(reason(url: "https://www.dashlane.com/", in: .defaults) == nil)
    #expect(reason(url: "https://account.proton.me/", in: .defaults) == nil)
    #expect(reason(url: "https://myaccount.google.com/", in: .defaults) == nil)
}

@Test func defaultsDetectPrivateWindowsOfCommonBrowsers() {
    let titles = [
        "Mozilla Firefox Private Browsing",
        "New Tab - Google Chrome (Incognito)",
        "New tab - Profile 1 - Microsoft Edge InPrivate",
    ]
    for title in titles {
        #expect(ExclusionList.defaults.isPrivateWindow(title: title))
    }
}

@Test(arguments: [
    "Neuer Tab (anonym)",
    "Nueva pestaña (Incógnito)",
    "Nouvel onglet (Navigation privée)",
    "新しいタブ（シークレット モード）",
    "新标签页（无痕）",
    "새 탭 (시크릿 모드)",
    "Новая вкладка (инкогнито)",
    "Neuer Tab — Privater Modus",
    "Nuova scheda — Navigazione anonima",
    "Nowa karta — Tryb prywatny",
    "新しいタブ — プライベートブラウジング",
    "New Tab (Private)",
    "Neuer Tab (Privat)",
    "Nueva pestaña (Privado)",
])
func defaultsDetectTranslatedPrivateWindow(title: String) {
    #expect(ExclusionList.defaults.isPrivateWindow(title: title))
}

@Test(arguments: [
    "Privacy policy - Google Chrome",
    "Datenschutz und anonyme Umfragen - Google Chrome",
    "Private equity firms - Wikipedia - Mozilla Firefox",
])
func defaultsKeepOrdinaryWindowsWithPrivacyWords(title: String) {
    #expect(!ExclusionList.defaults.isPrivateWindow(title: title))
}

@Test func userAddedHostIsBlocked() {
    var custom = ExclusionList.defaults
    custom.hosts.append("mycreditunion.org")
    #expect(
        reason(url: "https://online.mycreditunion.org/login", in: custom)
            == .blockedHost("mycreditunion.org")
    )
}

@Test func typedEntryFormsStillBlockTheSite() {
    let entries = [
        "https://bank.com",
        "http://bank.com/",
        "bank.com/",
        "bank.com/login?next=/home#top",
        "*.bank.com",
        ".bank.com",
        "bank.com:443",
        "  Bank.COM.  ",
        "HTTPS://user:pw@www.Bank.com:8443/x",
    ]
    for entry in entries {
        let custom = ExclusionList(bundleIDs: [], hosts: [entry], privateWindowMarkers: [])
        let subdomain = entry.contains("www.") ? "https://www.bank.com" : "https://secure.bank.com"
        #expect(reason(url: subdomain + "/a", in: custom) == .blockedHost(entry), "\(entry)")
        #expect(reason(url: "https://notbank.com", in: custom) == nil, "\(entry)")
    }
}

@Test func unicodeEntryBlocksPunycodeHost() {
    let custom = ExclusionList(bundleIDs: [], hosts: ["bücher.de"], privateWindowMarkers: [])
    #expect(
        reason(url: "https://www.xn--bcher-kva.de/konto", in: custom)
            == .blockedHost("bücher.de")
    )
    #expect(reason(url: "https://bucher.de", in: custom) == nil)
}

@Test(arguments: [
    ("ελληνικά.gr", "https://xn--hxargifdar.gr/"),
    ("müller-straße.de", "https://xn--mller-strae-46a18a.de/"),
])
func unicodeEntryWithManyLettersBlocksPunycodeHost(entry: String, url: String) {
    let custom = ExclusionList(bundleIDs: [], hosts: [entry], privateWindowMarkers: [])
    #expect(reason(url: url, in: custom) == .blockedHost(entry))
}

@Test(arguments: ["bücher.de", "xn--bcher-kva.de"])
func entryBlocksUnicodeHost(entry: String) {
    let custom = ExclusionList(bundleIDs: [], hosts: [entry], privateWindowMarkers: [])
    #expect(reason(url: "https://www.bücher.de/konto", in: custom) == .blockedHost(entry))
}

@Test(arguments: ["例え。jp", "例え．jp", "例え｡jp"])
func wideFullStopSeparatesLabels(entry: String) {
    #expect(ExclusionList.normalizedEntry(entry) == "xn--r8jz45g.jp")
}

@Test func normalizedEntryStripsSchemePathPortAndWildcard() {
    #expect(ExclusionList.normalizedEntry("https://mybank.com") == "mybank.com")
    #expect(ExclusionList.normalizedEntry("*.mybank.com") == "mybank.com")
    #expect(ExclusionList.normalizedEntry(".mybank.com") == "mybank.com")
    #expect(ExclusionList.normalizedEntry("mybank.com/") == "mybank.com")
    #expect(ExclusionList.normalizedEntry("mybank.com:8080") == "mybank.com")
    #expect(ExclusionList.normalizedEntry("http://[::1]:8080/") == "::1")
    #expect(ExclusionList.normalizedEntry("bank.com/go?to=https://other.com") == "bank.com")
}

@Test func emptyOrJunkEntryBlocksNothing() {
    for entry in ["", "   ", "*", "*.", ".", "https://", "/"] {
        let custom = ExclusionList(bundleIDs: [], hosts: [entry], privateWindowMarkers: [])
        #expect(reason(url: "https://swift.org", in: custom) == nil, "\(entry)")
        #expect(reason(url: "https://bank.com", in: custom) == nil, "\(entry)")
    }
}

@Test func aSystemPasswordPromptIsSkippedEvenWhenTheListIsEmpty() {
    let empty = ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: [])
    let reason = empty.exclusionReason(
        bundleID: "com.apple.SecurityAgent",
        windowTitle: "",
        url: nil
    )
    #expect(reason == .blockedApp(bundleID: "com.apple.SecurityAgent"))
}
