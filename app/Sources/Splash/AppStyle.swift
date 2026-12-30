import AppKit
import ApplicationServices

/// How dictated text is written in one app or website.
struct AppStyle: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// The app's bundle identifier, or words in the window's title, as for a website.
    var match: String
    /// One of `stylings`.
    var styling = "semi-formal"
    var email = false
    var lists = false
    /// The user's own words on how to write, which Apple's model follows.
    var instructions = ""

    static let stylings = [("casual", "Casual"), ("semi-casual", "Semi-casual"), ("semi-formal", "Semi-formal"), ("formal", "Formal")]

    /// For an app that no rule names.
    static let others = AppStyle(name: "Other apps", match: "")

    static let standard = [
        AppStyle(name: "Mail", match: "com.apple.mail", styling: "formal", email: true),
        AppStyle(name: "Gmail", match: "Gmail", styling: "formal", email: true),
        AppStyle(name: "Outlook", match: "com.microsoft.Outlook", styling: "formal", email: true),
        AppStyle(name: "Messages", match: "com.apple.MobileSMS", styling: "casual"),
        AppStyle(name: "Slack", match: "com.tinyspeck.slackmacgap", styling: "semi-casual"),
        AppStyle(name: "Discord", match: "com.hnc.Discord", styling: "casual"),
        AppStyle(name: "WhatsApp", match: "net.whatsapp.WhatsApp", styling: "casual"),
    ]

    /// The rule of `rules` for the app in front: its own, else one of its window's title.
    @MainActor static func current(_ rules: [AppStyle], others: AppStyle) -> AppStyle {
        guard let front = NSWorkspace.shared.frontmostApplication else { return others }
        let title = windowTitle(of: front.processIdentifier)
        return rules.first { $0.match == front.bundleIdentifier }
            ?? rules.first { !$0.match.isEmpty && title.localizedCaseInsensitiveContains($0.match) }
            ?? others
    }

    /// Empty without the Accessibility permission.
    @MainActor private static func windowTitle(of process: pid_t) -> String {
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return "" }
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return title as? String ?? ""
    }
}
