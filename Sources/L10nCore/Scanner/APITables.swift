import Foundation
import SwiftSyntax

/// Known APIs and the argument labels that carry user-facing text.
enum APITables {
    struct Entry {
        let labels: Set<String>
        let role: String
    }

    /// Modules a known API may be qualified with (`SwiftUI.Text`).
    static let systemModules: Set<String> = [
        "Swift", "Foundation", "SwiftUI", "SwiftUICore", "UIKit", "AppKit", "UserNotifications", "AppIntents", "WidgetKit", "TipKit",
    ]

    /// The system's localization functions and `Text`: the label of the key and of the arguments after it.
    static let localizationFunctions: [String: (key: String, others: Set<String>)] = [
        "String": ("localized", ["defaultValue", "options", "table", "bundle", "locale", "comment"]),
        "AttributedString": ("localized", ["defaultValue", "options", "table", "bundle", "locale", "comment", "including"]),
        "LocalizedStringResource": ("_", ["defaultValue", "table", "bundle", "locale", "comment"]),
        "LocalizedStringKey": ("_", []),
        "NSLocalizedString": ("_", ["tableName", "bundle", "value", "comment"]),
        "Text": ("_", ["tableName", "bundle", "comment"]),
    ]

    /// The localization function, system module or `Bundle` whose name a token gives to something else: a
    /// type, function, variable, parameter, case, … Any place that is no reference to it counts.
    static func redeclaredName(_ token: TokenSyntax) -> String? {
        guard case .identifier = token.tokenKind, let parent = token.parent else { return nil }
        let name = unescaped(token)
        // `macro bundle() -> Bundle`, which may be older than Foundation's.
        if name == "bundle", parent.is(MacroDeclSyntax.self) { return "#bundle" }
        guard localizationFunctions[name] != nil || systemModules.contains(name) || name == "Bundle", !parent.is(ImportPathComponentSyntax.self),
            !parent.is(DeclReferenceExprSyntax.self),
            !parent.is(IdentifierTypeSyntax.self), !parent.is(MemberTypeSyntax.self)
        else { return nil }
        // Labels name nothing: `echo(SwiftUI: "value")`, `func echo(SwiftUI value: String)`, `(SwiftUI: String, other: String)`.
        if parent.is(LabeledExprSyntax.self) || parent.is(DeclNameArgumentSyntax.self) || parent.is(EnumCaseParameterSyntax.self) || parent.is(TupleTypeElementSyntax.self) {
            return nil
        }
        if let parameter = parent.as(FunctionParameterSyntax.self), parameter.secondName != nil, parameter.firstName.id == token.id { return nil }
        return name
    }

    /// Protocols of the system the types of localization functions conform to.
    static let localizationProtocols: [String: Set<String>] = [
        "String": literalProtocols.union(["StringProtocol", "Hashable", "Codable", "Decodable", "Encodable"]),
        "AttributedString": ["Equatable", "Hashable", "Sendable", "Codable", "Decodable", "Encodable", "ExpressibleByStringLiteral"],
        "LocalizedStringResource": literalProtocols.union(["Codable", "Decodable", "Encodable", "CustomLocalizedStringResourceConvertible"]),
        "LocalizedStringKey": literalProtocols,
        "Text": ["Equatable", "Sendable", "View"],
    ]
    private static let literalProtocols: Set<String> = [
        "Equatable", "Sendable", "ExpressibleByStringInterpolation", "ExpressibleByStringLiteral", "ExpressibleByExtendedGraphemeClusterLiteral",
        "ExpressibleByUnicodeScalarLiteral",
    ]

    /// Bundles that hold the catalogs of the code naming them; any other may be another module's.
    /// SwiftPM generates `.module`; elsewhere it is an accessor of the project's own.
    static let packageBundles: Set<String> = [".module", "Bundle.module", "Foundation.Bundle.module", "#bundle", ".atURL(Bundle.module.bundleURL)"]
    /// The app's bundle, also the default: another module's for a Swift package.
    static let mainBundles: Set<String> = [".main", "Bundle.main", "Foundation.Bundle.main", ".atURL(Bundle.main.bundleURL)"]

    /// Whether a `bundle:` argument names the bundle of the app or package the code is in.
    static func isOwnBundle(_ bundle: String) -> Bool { bundle == "#bundle()" || packageBundles.contains(bundle) || mainBundles.contains(bundle) }

    /// Types of the system whose parameters take no string literal.
    static let nonLiteralTypes: Set<String> = [
        "Date", "Int", "Double", "Float", "CGFloat", "Decimal", "Bool", "URL", "UUID", "Data", "Duration", "Image", "Text", "NSAttributedString",
    ]

    /// The name without backticks.
    static func unescaped(_ token: TokenSyntax) -> String { token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`")) }

    /// Whether the labels of `call` are those of the system's `function`.
    static func matchesSystem(_ call: FunctionCallExprSyntax, function: String) -> Bool {
        guard let signature = localizationFunctions[function], call.trailingClosure == nil else { return false }
        return call.arguments.first?.label?.text ?? "_" == signature.key && call.arguments.dropFirst().allSatisfy { signature.others.contains($0.label?.text ?? "_") }
    }

    /// SwiftUI APIs whose text parameter is a `LocalizedStringKey` when given a literal.
    static let swiftUIKeyAPIs: [String: Entry] = [
        "Text": Entry(labels: ["_"], role: "text"),
        "Button": Entry(labels: ["_"], role: "button"),
        "Label": Entry(labels: ["_"], role: "label"),
        "Toggle": Entry(labels: ["_"], role: "toggle"),
        "Picker": Entry(labels: ["_"], role: "picker"),
        "Link": Entry(labels: ["_"], role: "link"),
        "NavigationLink": Entry(labels: ["_"], role: "link"),
        "TextField": Entry(labels: ["_"], role: "placeholder"),
        "SecureField": Entry(labels: ["_"], role: "placeholder"),
        "Menu": Entry(labels: ["_"], role: "menu"),
        "Stepper": Entry(labels: ["_"], role: "label"),
        "DatePicker": Entry(labels: ["_"], role: "label"),
        "ColorPicker": Entry(labels: ["_"], role: "label"),
        "ProgressView": Entry(labels: ["_"], role: "label"),
        "GroupBox": Entry(labels: ["_"], role: "title"),
        "DisclosureGroup": Entry(labels: ["_"], role: "title"),
        "LabeledContent": Entry(labels: ["_"], role: "label"),
        "Section": Entry(labels: ["_"], role: "header"),
        "ContentUnavailableView": Entry(labels: ["_"], role: "title"),
        "Tab": Entry(labels: ["_"], role: "tab"),
        "navigationTitle": Entry(labels: ["_"], role: "title"),
        "navigationSubtitle": Entry(labels: ["_"], role: "subtitle"),
        "help": Entry(labels: ["_"], role: "help"),
        "accessibilityLabel": Entry(labels: ["_"], role: "a11yLabel"),
        "accessibilityHint": Entry(labels: ["_"], role: "a11yHint"),
        "accessibilityValue": Entry(labels: ["_"], role: "a11yValue"),
        "alert": Entry(labels: ["_"], role: "alertTitle"),
        "confirmationDialog": Entry(labels: ["_"], role: "dialogTitle"),
        "badge": Entry(labels: ["_"], role: "badge"),
        "searchable": Entry(labels: ["prompt"], role: "searchPrompt"),
    ]

    /// UIKit / AppKit / other APIs that take plain `String` text.
    static let stringAPIs: [String: Entry] = [
        "UIAlertController": Entry(labels: ["title", "message"], role: "alert"),
        "UIAlertAction": Entry(labels: ["title"], role: "button"),
        "UIBarButtonItem": Entry(labels: ["title"], role: "button"),
        "UIAction": Entry(labels: ["title", "subtitle", "discoverabilityTitle"], role: "action"),
        "UIMenu": Entry(labels: ["title"], role: "menu"),
        "UIContextualAction": Entry(labels: ["title"], role: "action"),
        "UIApplicationShortcutItem": Entry(labels: ["localizedTitle", "localizedSubtitle"], role: "shortcut"),
        "UNNotificationAction": Entry(labels: ["title"], role: "action"),
        "UNTextInputNotificationAction": Entry(labels: ["title", "textInputButtonTitle", "textInputPlaceholder"], role: "action"),
        "setTitle": Entry(labels: ["_"], role: "button"),
        "addButton": Entry(labels: ["withTitle"], role: "button"),
        "NSAttributedString": Entry(labels: ["string"], role: "text"),
        "NSMutableAttributedString": Entry(labels: ["string"], role: "text"),
        "AttributedString": Entry(labels: ["_"], role: "text"),
        "NSMenuItem": Entry(labels: ["title"], role: "menu"),
        "NSButton": Entry(labels: ["title", "checkboxWithTitle", "radioButtonWithTitle"], role: "button"),
        "NSTextField": Entry(labels: ["labelWithString", "wrappingLabelWithString", "string"], role: "label"),
    ]

    /// Property names whose assigned string value is user-facing.
    static let userFacingProperties: Set<String> = [
        "text", "title", "subtitle", "placeholder", "prompt", "message", "messageText", "informativeText",
        "accessibilityLabel", "accessibilityHint", "accessibilityValue", "toolTip", "stringValue",
        "headerText", "footerText", "secondaryText", "localizedTitle", "localizedSubtitle",
        "attributedTitle", "body", "headline", "caption", "label",
    ]

    /// Last camel-case word of a variable/parameter name that marks user-facing text.
    static let userFacingNameWords: Set<String> = [
        "title", "subtitle", "message", "label", "text", "caption", "placeholder", "prompt", "hint",
        "headline", "heading",
    ]

    /// Argument labels of unknown functions that carry user-facing text.
    static let userFacingLabels: Set<String> = [
        "title", "subtitle", "message", "label", "text", "caption", "placeholder", "prompt", "hint",
        "headline", "buttonTitle", "errorMessage", "header", "footer",
    ]

    /// Calls whose arguments are never user-facing.
    static let ignoredCallees: Set<String> = [
        "print", "debugPrint", "NSLog", "os_log", "assert", "assertionFailure", "precondition",
        "preconditionFailure", "fatalError", "dump", "Image", "UIImage", "NSImage", "Color", "UIColor",
        "NSColor", "URL", "URLRequest", "NSPredicate", "Notification", "NSNotification", "Selector",
        "accessibilityIdentifier", "UserDefaults", "Bundle", "NSRegularExpression", "Regex", "Logger",
        "fileImporter", "font", "debug", "trace", "notice", "fault", "critical",
        // Queue, lock and log names are identifiers for tools, never shown in the UI.
        "DispatchQueue", "OperationQueue", "OSLog", "OSSignposter", "Thread", "NSLock", "NSRecursiveLock",
        "DispatchSemaphore", "NSUserActivity", "NotificationCenter", "UNNotificationCategory",
    ]

    /// `userInfo` keys of `NSError` whose values are shown to users.
    static let errorUserInfoKeys: Set<String> = [
        "NSLocalizedDescriptionKey", "NSLocalizedFailureReasonErrorKey", "NSLocalizedRecoverySuggestionErrorKey",
        "NSLocalizedFailureErrorKey",
    ]

    /// Leading camel-case words of names that hold diagnostics, not UI text
    /// (`logMessage`, `debugDescription`, `traceLabel`).
    static let diagnosticNamePrefixes: Set<String> = ["log", "debug", "trace", "analytics", "telemetry", "internal"]

    static func isDiagnosticName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let firstWord = String(trimmed.prefix { !$0.isUppercase }).lowercased()
        return diagnosticNamePrefixes.contains(firstWord)
    }

    static func lastCamelWord(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        var lastWordStart = trimmed.startIndex
        for index in trimmed.indices where trimmed[index].isUppercase {
            lastWordStart = index
        }
        return trimmed[lastWordStart...].lowercased()
    }

    static func isUserFacingName(_ name: String) -> Bool {
        userFacingNameWords.contains(lastCamelWord(name))
    }
}
