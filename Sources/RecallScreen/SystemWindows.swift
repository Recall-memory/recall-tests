extension LeftOutFamily {
    static let systemDialogs = [
        "com.apple.appkit.xpc.openandsavepanelservice",
        "com.apple.appkit.xpc.trusteduiservice",
        "com.apple.authkitui.akauthorizationremoteviewservice",
        "com.apple.authorizationhost",
        "com.apple.authorizationhosthelper",
        "com.apple.autofillpanelservice",
        "com.apple.escrowsecurityalert",
        "com.apple.frameworks.diskimages.diuiagent",
        "com.apple.kerberosagent",
        "com.apple.localauthentication",
        "com.apple.localauthenticationremoteservice",
        "com.apple.netauthagent",
        "com.apple.passkituixpcservice",
        "com.apple.securityagent",
        "com.apple.securityagenthelper",
        "com.apple.usernotificationcenter",
        "com.apple.wifi.wifiagent",
    ]
}

extension AppPresence {
    static let systemPanels: Set<String> = [
        "com.apple.notificationcenterui", "com.apple.usernotificationcenter",
        "com.apple.chrono.widgetrenderer-activities", "com.apple.pipagent",
    ]
}
