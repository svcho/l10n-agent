import Foundation
import Testing

@testable import L10nCore

@Suite("Swift scanner")
struct ScannerTests {
    func scan(_ source: String, path: String = "App/View.swift") -> [StringSite] {
        SwiftScanner().scan(source: source, path: path)
    }

    @Test func swiftUIKeysAndLocalizedCalls() {
        let sites = scan(
            """
            import SwiftUI
            struct HomeView: View {
                var body: some View {
                    Text("Welcome")
                    Text("home.title")
                    Button("Save") {}
                    Text(String(localized: "Sign out"))
                    Text(String(localized: "a.missing.key"))
                    Text(String(localized: "a.defaulted.key", defaultValue: "Defaulted"))
                    Text(verbatim: "Raw")
                    Text(name)
                }
            }
            """)
        let byText = Dictionary(sites.map { ($0.displayText, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(byText["Welcome"]?.kind == .localizedText)
        #expect(byText["Welcome"]?.context == .swiftUIText)
        #expect(byText["home.title"]?.kind == .localizedKey)
        #expect(byText["Save"]?.kind == .localizedText)
        #expect(byText["Save"]?.role == "button")
        #expect(byText["Sign out"]?.context == .stringLocalizedCall)
        #expect(byText["a.missing.key"]?.kind == .localizedKey)
        #expect(byText["a.defaulted.key"]?.hasDefaultValue == true)
        #expect(byText["Raw"] == nil)
        #expect(byText["Defaulted"] == nil, "defaultValue: is part of the localized call")
        #expect(byText["Welcome"]?.enclosingType == "HomeView")
    }

    @Test func uiKitAndNamedValues() {
        let sites = scan(
            """
            import UIKit
            final class ProfileViewController: UIViewController {
                let headerTitle = "Profile"
                var subtitle: String { "Your account" }
                let reuseIdentifier = "cell"
                override func viewDidLoad() {
                    label.text = "Hello \\(user.name)"
                    label.text = isOn ? "On" : "Off"
                    label.text = nickname ?? "Anonymous"
                    navigationItem.title = "Edit profile"
                    button.setTitle("Done", for: .normal)
                    showError(title: "Oops", message: "Something went wrong")
                    let alert = UIAlertController(title: "Delete?", message: nil, preferredStyle: .alert)
                    print("Loaded profile")
                    logger.error("Failed to load")
                    let url = URL(string: "https://example.com/path")
                    UserDefaults.standard.set(true, forKey: "seenProfile")
                }
            }
            """)
        let texts = Set(sites.map(\.displayText))
        #expect(
            texts.isSuperset(of: ["Profile", "Your account", "Hello \\(user.name)", "On", "Off", "Anonymous", "Edit profile", "Done", "Oops", "Something went wrong", "Delete?"]))
        #expect(!texts.contains("cell"))
        #expect(!texts.contains("Loaded profile"))
        #expect(!texts.contains("Failed to load"))
        #expect(!texts.contains("https://example.com/path"))
        #expect(!texts.contains("seenProfile"))
        #expect(sites.allSatisfy { $0.kind == .unlocalized })
        let interpolated = sites.first { $0.hasInterpolation }
        #expect(interpolated?.segments == [.text("Hello "), .expression("user.name")])
    }

    @Test func concatenationIsReportedOnce() {
        let sites = scan(
            """
            import UIKit
            func update() { label.text = "Hello " + name + ", welcome" }
            """)
        #expect(sites.count == 1)
        #expect(sites[0].kind == .concatenation)
        #expect(sites[0].segments == [.text("Hello "), .expression("name"), .text(", welcome")])
        #expect(sites[0].originalCode == #""Hello " + name + ", welcome""#)
    }

    @Test func onlyLookupsAreReportedInsideInterpolations() {
        let sites = scan(
            ##"""
            struct V: View {
                var greeting: LocalizedStringResource { "Hi \(name ?? "Guest")" }
                var title: String { "Hi \(name ?? "Guest"), \(join(title: "More words"))" }
                var body: some View {
                    Text("Total \(flag ? "on sale" : "sold out") \(Text("World").bold())")
                    Text(verbatim: "\("\(String(localized: "a.deep.key"))")")
                    Text(verbatim: #"\#(NSLocalizedString("a.raw.key", comment: "")) \(String(localized: "not code"))"#)
                }
            }
            """##)
        #expect(
            sites.map(\.displayText) == [
                #"Hi \(name ?? "Guest")"#, #"Hi \(name ?? "Guest"), \(join(title: "More words"))"#,
                #"Total \(flag ? "on sale" : "sold out") \(Text("World").bold())"#, "World", "a.deep.key", "a.raw.key",
            ])
        #expect(sites.suffix(3).map(\.kind) == [.localizedText, .localizedKey, .localizedKey])
        // `Text(String(localized:))` cannot hold a styled Text or an Image; only the inner text is fixable.
        #expect(sites[2].unfixableReason?.contains("SwiftUI Text or Image") == true)
        #expect(sites.suffix(3).allSatisfy { !$0.fixable }, "nested text is reported, not rewritten")
        // Labels a localized String has no interpolation for.
        for text in [#"Text("Today \(date, style: .relative)")"#, #""\(Text("Ends \(timerInterval: range)"))""#, #"Button("Total \(sum, formatter: money)") {}"#] {
            #expect(scan("let a = \(text)").map(\.fixable) == [false], "\(text)")
        }
        // A string with values of its own inside another one is reported, not rewritten.
        let nested = scan(#"let a = "\(String(localized: "From \(value)"))""#)
        #expect(nested.map(\.kind) == [.localizedText] && nested.allSatisfy { !$0.fixable })
        // Other types may share a name with a known API.
        #expect(scan(#"let a = ["\(PDF.Text("PDF heading"))", PDF.Text.init("Heading"), Kit.Button("Save")]"#).isEmpty)
        #expect(scan(#"let a = ["\(SwiftUI.Text("Heading"))", Swift.String.init(localized: "Save all")]"#).count == 2)
        // The other value decides the type, so these may be plain Strings; two literals are lookups.
        #expect(scan(#"let a = "\(Text(name ?? "home.sub")) \(Text(flag ? name : ("Some guest")))""#).isEmpty)
        #expect(scan(#"let a = "\(NSLocalizedString(key ?? "home.sub", comment: "")) \(String(localized: flag ? key : "home.on"))""#).map(\.key) == ["home.sub", "home.on"])
    }

    @Test func skipsPreviewsDebugTestsAndAttributes() {
        let source = """
            import SwiftUI
            struct V: View {
                var body: some View { Text("Shown") }
                #if DEBUG
                func debug() { label.text = "Debug only" }
                #else
                func release() { label.text = "Release text" }
                #endif
                @available(*, deprecated, message: "Use something else")
                func old() {}
            }
            #Preview { Text("Preview text") }
            struct V_Previews: PreviewProvider { static var previews: some View { Text("Old preview") } }
            """
        let texts = Set(scan(source).map(\.displayText))
        #expect(texts == ["Shown", "Release text"])
        #expect(scan(source, path: "AppTests/ViewTests.swift").isEmpty)
        #expect(scan("import XCTest\nfunc t() { label.text = \"x y\" }").isEmpty)
    }

    @Test func ignoresStringsWithoutWords() {
        let texts = scan(
            """
            import SwiftUI
            struct V: View { var body: some View { VStack { Text("•"); Text("\\(count)"); Text("—"); Text("A") } } }
            """)
        #expect(texts.filter { $0.kind != .nonText }.isEmpty)
        #expect(scan(#"let a = "\(String(localized: "x.1"))""#).map(\.kind) == [.localizedKey], "one letter is enough for a key")
        #expect(scan(#"let a = "\(Text("Welcome " + name))""#).isEmpty, "a runtime String is no lookup")
        // Letterless literals are still extracted by Xcode; they are reported as non-text keys.
        #expect(texts.filter { $0.kind == .nonText }.map(\.key) == ["•", "%lld", "—"])
    }

    @Test func customUserFacingAPIs() {
        let scanner = SwiftScanner(userFacing: UserFacingAPIs(functions: [.init(name: "PrimaryButton", labels: ["_"])], properties: ["headlineCopy"]))
        let sites = scanner.scan(
            source: """
                func f() {
                    PrimaryButton("Continue now") {}
                    model.headlineCopy = "Big news"
                }
                """, path: "A.swift")
        #expect(Set(sites.map(\.displayText)) == ["Continue now", "Big news"])
    }

    @Test func multilineAndRawLiteralsAreReportedButNotFixable() {
        let sites = scan(
            """
            func f() {
                label.text = \"\"\"
                Long text
                here
                \"\"\"
                label.text = #"Raw "quoted" text"#
            }
            """)
        #expect(sites.count == 2)
        #expect(sites.allSatisfy { !$0.fixable })
        #expect(sites[1].staticText == #"Raw "quoted" text"#)
    }

    @Test func extensionNestedTypeNaming() {
        let source = """
            extension Outer.Inner {
                init(title: LocalizedStringKey) {}
                var color: Color { .primary }
                var body: some View { Text("Hello") }
            }
            """
        #expect(scan(source).first?.enclosingType == "Outer.Inner")
        let index = ProjectIndex.build(sources: [source])
        #expect(index.localizedParameters["Inner"]?["title"] == "LocalizedStringKey")
        #expect(index.localizedParameters["Outer.Inner"] == nil)
        #expect(ProjectIndex.implicitMembers(in: source) == ["Inner": ["primary"]])
    }
}
