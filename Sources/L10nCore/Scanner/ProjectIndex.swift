import Foundation
import SwiftParser
import SwiftSyntax

/// Facts gathered from every Swift file of the project before scanning a single file,
/// so per-file decisions can use declarations and references elsewhere in the project.
public struct ProjectIndex: Sendable, Equatable {
    /// Function or type name → argument labels whose parameter is declared
    /// `LocalizedStringKey` or `LocalizedStringResource` (`func alert(title: LocalizedStringKey)`).
    /// Literals passed there are localization lookups, not plain text.
    /// Values are label → `LocalizedStringKey` or `LocalizedStringResource`.
    public var localizedParameters: [String: [String: String]] = [:]
    /// Properties and functions whose every reference is an argument of a logging call
    /// (`logger.warning(issue.warningMessage)`); their text is not user-facing.
    public var logOnlyNames: Set<String> = []
    /// Every complete string literal value (no interpolation), byte-exact.
    public var literals: Set<ByteKey> = []
    /// Text before the first interpolation of interpolated literals (`"settings.\(name)"` → `settings.`).
    public var literalPrefixes: Set<String> {
        get { Set(prefixKeys.map(\.string)) }
        set { prefixKeys = Set(newValue.map(ByteKey.init)) }
    }
    /// The same prefixes, byte-exact.
    var prefixKeys: Set<ByteKey> = []
    /// Every identifier used in an expression (decl references and member names).
    public var identifiers: Set<String> = []
    /// Localization functions (`Text`, `NSLocalizedString`, …) and system modules whose name the
    /// project declares itself.
    var declarations: Set<String> = []
    /// Initializers of extensions that may stand in for a function of the system (`String(localized:)`).
    var keyInitializers: Set<KeyInitializer> = []
    /// Argument labels of the project's own interpolations (`appendInterpolation(_:format:)`); `_`
    /// for one that takes a lone value (`appendInterpolation(_ price: Money)`).
    var interpolationLabels: Set<String> = []
    /// Names declared with `typealias` and what they stand for.
    var aliases: [String: Set<String>] = [:]
    /// Structs, classes, enums and actors of the project, and its protocols.
    var concreteTypes: Set<String> = []
    /// What extensions and protocol declarations add to a type (`ExpressibleByStringLiteral`, `Identifiable`).
    var conformances: [String: Set<String>] = [:]
    var protocols: Set<String> = []
    /// Shapes of the keys some call gives a default value (they stand for text of their own), with
    /// the types it is declared to make (`let copy: Copy = .init("404", defaultValue: …)`).
    var keysWithDefault: [ByteKey: Set<String>] = [:]
    /// `main` and `module` properties the project adds to a type it does not declare itself, which
    /// may be a bundle.
    var bundleAccessors: Set<BundleAccessor> = []
    /// Whether the project declares a `count` that may not be an `Int`.
    var hasOtherCount = false
    /// Set when some file could not be read, which may declare anything.
    var hasUnreadDeclarations = false
    /// The same literal, prefix and identifier sets per file (standardized path), so key
    /// usage can be checked for the files of one target.
    public var files: [String: References] = [:]

    struct KeyInitializer: Sendable, Hashable {
        /// The extended type and the protocols `Self` must conform to.
        let extendedTypes: [String]
        let function: String
        /// Type of the key's parameter, empty when it is no plain name.
        let keyType: String
        /// Labels a call must have besides the key's.
        let required: Set<String>
        /// Labels of all parameters, in order (`_` for none).
        let labels: [String]

        /// Whether a call with `arguments` (labels in order) fits.
        func accepts(_ arguments: [String]) -> Bool {
            var parameters = labels[...]
            for argument in arguments {
                guard let index = parameters.firstIndex(of: argument) else { return false }
                parameters = parameters[(index + 1)...]
            }
            return required.isSubset(of: arguments)
        }
    }

    public struct References: Sendable, Equatable {
        public var literals: Set<ByteKey> = []
        public var literalPrefixes: Set<String> {
            get { Set(prefixKeys.map(\.string)) }
            set { prefixKeys = Set(newValue.map(ByteKey.init)) }
        }
        /// The same prefixes, byte-exact.
        var prefixKeys: Set<ByteKey> = []
        /// The keys Xcode extracts for interpolated literals (`"\(count) attempts"`), as `keyShape`s.
        var shapes: Set<ByteKey> = []
        public var identifiers: Set<String> = []
    }

    public init() {}

    /// An index of the files the project includes, which also knows the declarations of the others.
    static func build(project: Project) -> ProjectIndex {
        var index = build(files: project.swiftFiles)
        let included = Set(project.swiftFiles.map(\.standardizedFileURL.path))
        guard let files = project.allSwiftFiles() else {
            index.hasUnreadDeclarations = true
            return index
        }
        for file in files where !included.contains(file.standardizedFileURL.path) {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else {
                index.hasUnreadDeclarations = true
                continue
            }
            let visitor = IndexVisitor()
            visitor.walk(Parser.parse(source: source))
            index.addDeclarations(of: visitor)
        }
        return index
    }

    public static func build(files: [URL]) -> ProjectIndex {
        let sources = files.compactMap { url in (try? String(contentsOf: url, encoding: .utf8)).map { (url.standardizedFileURL.path, $0) } }
        var index = build(named: sources)
        index.hasUnreadDeclarations = sources.count < files.count
        return index
    }

    /// Builds an index from in-memory sources.
    public static func build(sources: [String]) -> ProjectIndex {
        build(named: sources.enumerated().map { ("source\($0.offset)", $0.element) })
    }

    static func build(named sources: [(path: String, source: String)]) -> ProjectIndex {
        var index = ProjectIndex()
        var references: [String: (total: Int, logging: Int)] = [:]
        var parameters: [String: [String: String]] = [:]
        for (path, source) in sources { index.add(source: source, path: path, references: &references, parameters: &parameters) }
        index.logOnlyNames = Set(
            references.compactMap { name, counts in
                counts.total > 0 && counts.total == counts.logging ? name : nil
            })
        // Keep a parameter only when every declaration with that name and label is localized
        // (`A.show(title: LocalizedStringKey)` next to `B.show(title: String)` stays plain text).
        index.localizedParameters = parameters.compactMapValues { labels in
            let localized = labels.filter { IndexVisitor.localizedType($0.value) != nil }
            return localized.isEmpty ? nil : localized
        }
        return index
    }

    static func mergeParameter(_ type: String, name: String, label: String, into parameters: inout [String: [String: String]]) {
        if let existing = parameters[name]?[label], existing != type {
            parameters[name]?[label] = "conflict"
        } else {
            parameters[name, default: [:]][label] = type
        }
    }

    private mutating func add(source: String, path: String, references: inout [String: (total: Int, logging: Int)], parameters: inout [String: [String: String]]) {
        let visitor = IndexVisitor()
        visitor.walk(Parser.parse(source: source))
        addDeclarations(of: visitor)
        for (name, labels) in visitor.parameters {
            for (label, type) in labels { Self.mergeParameter(type, name: name, label: label, into: &parameters) }
        }
        literals.formUnion(visitor.literals)
        prefixKeys.formUnion(visitor.prefixKeys)
        identifiers.formUnion(visitor.identifiers)
        files[path] = References(literals: visitor.literals, prefixKeys: visitor.prefixKeys, shapes: visitor.shapes, identifiers: visitor.identifiers)
        for (name, counts) in visitor.references {
            let existing = references[name] ?? (0, 0)
            references[name] = (existing.total + counts.total, existing.logging + counts.logging)
        }
    }

    private mutating func addDeclarations(of visitor: IndexVisitor) {
        declarations.formUnion(visitor.declarations)
        keyInitializers.formUnion(visitor.keyInitializers)
        interpolationLabels.formUnion(visitor.interpolationLabels)
        aliases.merge(visitor.aliases) { $0.union($1) }
        concreteTypes.formUnion(visitor.concreteTypes)
        conformances.merge(visitor.conformances) { $0.union($1) }
        protocols.formUnion(visitor.protocols)
        keysWithDefault.merge(visitor.keysWithDefault) { $0.union($1) }
        hasOtherCount = hasOtherCount || visitor.hasOtherCount
        bundleAccessors.formUnion(visitor.bundleAccessors)
    }

    /// Whether `.main` or `.module` may be an accessor of the project: one of `Bundle`, or, where the
    /// call takes it too, of `LocalizedStringResource.BundleDescription`, also by an alias or a protocol.
    func mayReplace(_ accessor: String, takesDescription: Bool) -> Bool {
        bundleAccessors.contains { candidate in
            guard candidate.name == accessor else { return false }
            let names = resolved(candidate.type)
            let isBundle = !names.isDisjoint(with: ["Bundle", "NSBundle"])
            if isBundle || names.contains("BundleDescription") { return isBundle || takesDescription }
            return (!candidate.makesItself || names.contains("Optional")) && concreteTypes.isDisjoint(with: names)
        }
    }

    struct BundleAccessor: Sendable, Hashable {
        let name: String
        let type: String
        /// `extension Color { static let main = Color("Main") }`
        let makesItself: Bool
    }

    /// `type` and every name it may stand for.
    private func resolved(_ type: String) -> Set<String> {
        var names: Set<String> = [type]
        while true {
            let targets = names.reduce(into: names) { $0.formUnion(aliases[$1] ?? []) }
            if targets == names { return names }
            names = targets
        }
    }

    private static let typesWithDefaultValue: Set<String> = ["LocalizedStringResource", "String", "AttributedString"]

    /// Whether some call gives `key` a default value.
    func hasDefaultValue(_ key: String) -> Bool {
        keysWithDefault[SwiftScanner.keyShape(key)]?.contains { !resolved($0).isDisjoint(with: Self.typesWithDefaultValue) } == true
    }

    /// The protocols the type of `function` conforms to, those the project adds included
    /// (`extension Text: Row`, `protocol Row: Identifiable`).
    private func adoptedProtocols(of function: String) -> Set<String> {
        var names = APITables.localizationProtocols[function] ?? []
        for (type, adopted) in conformances where resolved(type).contains(function) { names.formUnion(adopted) }
        while true {
            let all = names.reduce(into: names) { result, name in
                result.formUnion(resolved(name))
                result.formUnion(conformances[name] ?? [])
            }
            if all == names { return names }
            names = all
        }
    }

    /// Whether an extension of all of `types` may add an initializer to the type of `function`.
    private func extends(_ types: [String], function: String) -> Bool {
        let adopted = adoptedProtocols(of: function)
        return types.allSatisfy { type in
            let names = resolved(type)
            if names.contains(function) || !names.isDisjoint(with: adopted) { return true }
            // Few types of other modules have an `init(localized:)`, so one of an unknown type counts.
            return APITables.localizationFunctions[function]?.key == "localized" && names.isDisjoint(with: concreteTypes.union(protocols))
        }
    }

    /// Unless `type` is one of the system that does not.
    private func takesLiteral(_ type: String) -> Bool {
        !APITables.nonLiteralTypes.contains(type) || concreteTypes.contains(type) || aliases[type] != nil || conformances.keys.contains { resolved($0).contains(type) }
    }

    /// Whether a call with the system's labels for `function` may go to an initializer of the project.
    func mayOverload(_ function: String, call: FunctionCallExprSyntax) -> Bool {
        let arguments = call.arguments.map { $0.label.map(APITables.unescaped) ?? "_" }
        return hasUnreadDeclarations
            || keyInitializers.contains {
                $0.function == function && $0.accepts(arguments) && takesLiteral($0.keyType)
                    && extends($0.extendedTypes, function: function)
            }
    }

    /// Implicit member references (`.macSettingsHotkeyTitle`, `.Settings.title`) by enclosing
    /// type (`""` at top level): the generated-symbol uses of a file.
    public static func implicitMembers(in source: String) -> [String: [String]] {
        final class Visitor: SyntaxVisitor {
            var result: [String: [String]] = [:]
            override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
                // `.name`, or `.Table.name` for a namespaced table.
                let isImplicit = node.base == nil || node.base?.as(MemberAccessExprSyntax.self)?.base == nil
                if isImplicit, node.parent?.as(MemberAccessExprSyntax.self) == nil {
                    result[IndexVisitor.enclosingTypeName(of: Syntax(node)) ?? "", default: []].append(node.declName.baseName.text)
                }
                return .visitChildren
            }
        }
        let visitor = Visitor(viewMode: .sourceAccurate)
        visitor.walk(Parser.parse(source: source))
        return visitor.result
    }

    /// Member calls that log rather than show text (`logger.warning(...)`, `os.log(...)`).
    static let loggingMethods: Set<String> = ["debug", "info", "notice", "warning", "error", "fault", "critical", "trace", "log"]
    /// Free functions that log or trap.
    static let loggingFunctions: Set<String> = [
        "print", "debugPrint", "NSLog", "os_log", "dump", "assert", "assertionFailure", "precondition",
        "preconditionFailure", "fatalError",
    ]

    /// Words in a receiver's name that mark it as a logger (`logger`, `PangiLogger.accounts`, `os.log`).
    static let loggerWords: Set<String> = ["log", "logger", "logging", "oslog", "signposter"]

    /// Whether `call` is a logging call: a logging free function, or `debug/info/…(…)` on a
    /// receiver whose name says it is a logger (`toast.info(…)` and `hud.error(…)` are UI).
    static func isLoggingCall(_ call: FunctionCallExprSyntax) -> Bool {
        if let reference = call.calledExpression.as(DeclReferenceExprSyntax.self) {
            return loggingFunctions.contains(reference.baseName.text)
        }
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self), let base = member.base,
            loggingMethods.contains(member.declName.baseName.text)
        {
            return looksLikeLogger(base)
        }
        return false
    }

    static func looksLikeLogger(_ expression: ExprSyntax) -> Bool {
        var names: [String] = []
        var current: ExprSyntax? = expression
        while let node = current {
            if let member = node.as(MemberAccessExprSyntax.self) {
                names.append(member.declName.baseName.text)
                current = member.base
            } else if let reference = node.as(DeclReferenceExprSyntax.self) {
                names.append(reference.baseName.text)
                current = nil
            } else {
                current = nil
            }
        }
        return names.contains { name in
            name == "os" || KeySuggester.splitCamel(name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))).contains { loggerWords.contains($0.lowercased()) }
        }
    }
}

private final class IndexVisitor: SyntaxVisitor {
    /// Function or type name → label → `LocalizedStringKey`, `LocalizedStringResource`, `plain` or `conflict`.
    var parameters: [String: [String: String]] = [:]
    var literals: Set<ByteKey> = []
    var shapes: Set<ByteKey> = []
    var prefixKeys: Set<ByteKey> = []
    var identifiers: Set<String> = []
    var declarations: Set<String> = []
    var keyInitializers: Set<ProjectIndex.KeyInitializer> = []
    var interpolationLabels: Set<String> = []
    var aliases: [String: Set<String>] = [:]
    var concreteTypes: Set<String> = []
    var conformances: [String: Set<String>] = [:]
    var protocols: Set<String> = []
    var keysWithDefault: [ByteKey: Set<String>] = [:]
    var references: [String: (total: Int, logging: Int)] = [:]
    var hasOtherCount = false
    var bundleAccessors: Set<ProjectIndex.BundleAccessor> = []

    init() { super.init(viewMode: .sourceAccurate) }

    static func localizedType(_ type: String) -> String? {
        let base = type.hasSuffix("?") ? String(type.dropLast()) : type
        return ["LocalizedStringKey", "LocalizedStringResource"].contains(base) ? base : nil
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        if let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier, node.parent?.parent?.parent?.is(MemberBlockItemSyntax.self) == true {
            noteBundleAccessor(APITables.unescaped(name), node)
            noteCount(name, node.typeAnnotation?.type, isInteger: node.initializer?.value.is(IntegerLiteralExprSyntax.self) == true)
        }
        return .visitChildren
    }

    /// `extension LocalizedStringResource.BundleDescription { static var module: Self { … } }`
    private func noteBundleAccessor(_ name: String, _ node: PatternBindingSyntax) {
        guard ["main", "module"].contains(name), let declaration = node.parent?.parent?.as(VariableDeclSyntax.self),
            declaration.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }),
            let type = sequence(first: Syntax(node), next: \.parent).first(where: { $0.isProtocol((any DeclGroupSyntax).self) })?.as(ExtensionDeclSyntax.self)
        else { return }
        let made = node.typeAnnotation.map { Self.typeName($0.type) } ?? node.initializer?.value.as(FunctionCallExprSyntax.self)?.calledExpression.trimmedDescription
        let extended = Self.extendedTypes(type.extendedType, clauses: [type.genericWhereClause])
        // `extension NSObjectProtocol where Self == Bundle` or any other protocol may reach a bundle.
        for type in extended { bundleAccessors.insert(.init(name: name, type: type, makesItself: made == type)) }
    }

    override func visit(_ node: TupleTypeElementSyntax) -> SyntaxVisitorContinueKind {
        if let name = node.firstName { noteCount(name, node.type, isInteger: false) }
        return .visitChildren
    }

    /// `record.count` may go to `subscript(dynamicMember:)`.
    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        if node.attributeName.trimmedDescription.hasSuffix("dynamicMemberLookup") { hasOtherCount = true }
        return .visitChildren
    }

    override func visit(_ node: EnumCaseElementSyntax) -> SyntaxVisitorContinueKind {
        noteCount(node.name, nil, isInteger: false)
        return .visitChildren
    }

    /// `(count: Int32(7), enabled: true)`
    override func visit(_ node: TupleExprSyntax) -> SyntaxVisitorContinueKind {
        for element in node.elements {
            if let label = element.label { noteCount(label, nil, isInteger: element.expression.is(IntegerLiteralExprSyntax.self)) }
        }
        return .visitChildren
    }

    private func noteCount(_ name: TokenSyntax, _ type: TypeSyntax?, isInteger: Bool) {
        guard APITables.unescaped(name) == "count" else { return }
        if type.map({ !["Int", "Swift.Int"].contains($0.trimmedDescription) }) ?? !isInteger { hasOtherCount = true }
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        noteConformances(of: Self.typeName(node.extendedType), node.inheritanceClause)
        return .visitChildren
    }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        let name = APITables.unescaped(node.name)
        noteConformances(of: name, node.inheritanceClause)
        // `protocol Row where Self: Identifiable`
        conformances[name, default: []].formUnion(Self.constraints(of: [node.genericWhereClause]).protocols)
        return .visitChildren
    }

    private func noteConformances(of type: String, _ clause: InheritanceClauseSyntax?) {
        guard let clause else { return }
        conformances[type, default: []].formUnion(clause.inheritedTypes.flatMap { Self.typeNames($0.type) })
    }

    /// `NSAttributedString` for `Foundation.NSAttributedString?`; empty for types without a name.
    private static func typeName(_ type: TypeSyntax) -> String {
        if let optional = type.as(OptionalTypeSyntax.self) { return typeName(optional.wrappedType) }
        if let attributed = type.as(AttributedTypeSyntax.self) { return typeName(attributed.baseType) }
        if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1, let element = tuple.elements.first { return typeName(element.type) }
        return (type.as(IdentifierTypeSyntax.self)?.name ?? type.as(MemberTypeSyntax.self)?.name).map(APITables.unescaped) ?? ""
    }

    /// The names of `View & Equatable`, or the only one.
    private static func typeNames(_ type: TypeSyntax) -> [String] {
        type.as(CompositionTypeSyntax.self)?.elements.map { typeName($0.type) } ?? [typeName(type)]
    }

    /// The types an initializer of an extension of `type` adds to: `Text` for `where Self == SwiftUI.Text`,
    /// else `type` and the protocols of `where Self: View & Equatable`.
    private static func extendedTypes(_ type: TypeSyntax, clauses: [GenericWhereClauseSyntax?]) -> [String] {
        let constraints = constraints(of: clauses)
        return constraints.exact.map { [$0] } ?? typeNames(type) + constraints.protocols
    }

    /// What `where` clauses ask of `Self`.
    private static func constraints(of clauses: [GenericWhereClauseSyntax?]) -> (exact: String?, protocols: [String]) {
        var protocols: [String] = []
        for requirement in clauses.compactMap({ $0 }).flatMap({ Array($0.requirements) }) {
            switch requirement.requirement {
            case .sameTypeRequirement(let same):
                let sides = [Syntax(same.leftType), Syntax(same.rightType)].map { side in side.as(TypeSyntax.self).map { typeName($0) } ?? "" }
                if let index = sides.firstIndex(of: "Self") { return (sides[1 - index], []) }
            case .conformanceRequirement(let conformance):
                if typeName(conformance.leftType) == "Self" { protocols += typeNames(conformance.rightType) }
            default:
                continue
            }
        }
        return (nil, protocols)
    }

    private func record(parameters: FunctionParameterListSyntax, as name: String) {
        for parameter in parameters {
            let type = Self.localizedType(parameter.type.trimmedDescription) ?? "plain"
            ProjectIndex.mergeParameter(type, name: name, label: parameter.firstName.text, into: &self.parameters)
        }
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        record(parameters: node.signature.parameterClause.parameters, as: node.name.text)
        if node.name.text == "??" { declarations.insert("??") }
        if APITables.unescaped(node.name) == "appendInterpolation" {
            let parameters = node.signature.parameterClause.parameters
            interpolationLabels.formUnion(parameters.map { APITables.unescaped($0.firstName) }.filter { $0 != "_" })
            if parameters.first?.firstName.text == "_", parameters.dropFirst().allSatisfy({ $0.defaultValue != nil }) { interpolationLabels.insert("_") }
        }
        return .visitChildren
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        if let type = Self.enclosingTypeName(of: Syntax(node)) {
            record(parameters: node.signature.parameterClause.parameters, as: type)
        }
        // Only an extension adds to a type of the system.
        var container = node.parent
        while let parent = container, !parent.isProtocol((any DeclGroupSyntax).self) { container = parent.parent }
        if let container = container?.as(ExtensionDeclSyntax.self) {
            let types = Self.extendedTypes(container.extendedType, clauses: [container.genericWhereClause, node.genericWhereClause])
            let parameters = node.signature.parameterClause.parameters
            for (function, signature) in APITables.localizationFunctions {
                // `init(_ date: Date)` takes no literal, `init(_ text: String, color: Color)` more than the system's.
                guard let key = parameters.first(where: { APITables.unescaped($0.firstName) == signature.key }) else { continue }
                let required = Set(
                    parameters.filter { $0.id != key.id && $0.defaultValue == nil && $0.ellipsis == nil && !$0.type.is(PackExpansionTypeSyntax.self) }.map {
                        APITables.unescaped($0.firstName)
                    })
                guard required.isSubset(of: signature.others) else { continue }
                // A generic parameter may have any name.
                let keyType = node.genericParameterClause == nil ? Self.typeName(key.type) : ""
                keyInitializers.insert(
                    .init(extendedTypes: types, function: function, keyType: keyType, required: required, labels: parameters.map { APITables.unescaped($0.firstName) }))
            }
        }
        return .visitChildren
    }

    /// Memberwise initializers: stored `let`/`var` properties typed as localized strings.
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        for member in node.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self),
                !variable.modifiers.contains(where: { $0.name.text == "static" })
            else { continue }
            for binding in variable.bindings where binding.accessorBlock == nil {
                guard let identifier = binding.pattern.as(IdentifierPatternSyntax.self), let annotation = binding.typeAnnotation else { continue }
                let type = Self.localizedType(annotation.type.trimmedDescription) ?? "plain"
                ProjectIndex.mergeParameter(type, name: node.name.text, label: identifier.identifier.text, into: &parameters)
            }
        }
        return .visitChildren
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        aliases[APITables.unescaped(node.name), default: []].formUnion(Self.typeNames(node.initializer.value))
        return .visitChildren
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        if let name = APITables.redeclaredName(token) { declarations.insert(name) }
        // The only identifier a type declaration holds itself is its name.
        if case .identifier = token.tokenKind, let parent = token.parent, parent.isProtocol((any DeclGroupSyntax).self) {
            if parent.is(ProtocolDeclSyntax.self) { protocols.insert(APITables.unescaped(token)) } else { concreteTypes.insert(APITables.unescaped(token)) }
        }
        return .visitChildren
    }

    /// The type a call with a default value makes: `LocalizedStringResource` for all localization
    /// functions (`String(localized: "404", defaultValue: "Page not found")`,
    /// `NSLocalizedString("404", value: …)`, `bundle.localizedString(forKey: "404", value: …)`).
    private static func typeWithDefaultValue(_ call: FunctionCallExprSyntax) -> String? {
        let labels = call.arguments.map { $0.label?.text ?? "_" }
        let resource = "LocalizedStringResource"
        var callee = call.calledExpression
        if let member = callee.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init" {
            guard let base = member.base else {
                guard let key = labels.first, ["_", "localized"].contains(key), labels.contains("defaultValue") else { return nil }
                // An argument may be a resource; a variable says what it is.
                return call.parent?.as(InitializerClauseSyntax.self)?.parent?.as(PatternBindingSyntax.self)?.typeAnnotation.map { typeName($0.type) } ?? resource
            }
            callee = base
        }
        let token = callee.as(DeclReferenceExprSyntax.self)?.baseName ?? callee.as(MemberAccessExprSyntax.self)?.declName.baseName
        guard let name = token.map(APITables.unescaped) else { return nil }
        if name == "localizedString" || name == "NSLocalizedString" {
            // An interpolated key is a finished string at runtime, not a format.
            let isStatic = call.arguments.first.map { keyLiterals($0.expression).contains { $0.representedLiteralValue != nil } } ?? false
            return isStatic && labels.first == (name == "localizedString" ? "forKey" : "_") && labels.contains("value") ? resource : nil
        }
        guard let signature = APITables.localizationFunctions[name] else {
            // Maybe an alias: `Copy("404", defaultValue: …)`, `Message(localized: "404", defaultValue: …)`
            return labels.first.map(["_", "localized"].contains) == true && labels.contains("defaultValue") ? name : nil
        }
        return labels.first == signature.key && labels.contains("defaultValue") ? resource : nil
    }

    /// The literals a key argument may be, also behind parentheses, casts, ternaries and `??`
    /// (`"404" as StaticString`, `isMissing ? "404" : "500"`).
    private static func keyLiterals(_ expression: ExprSyntax) -> [StringLiteralExprSyntax] {
        let value = expression.withoutParentheses
        if let literal = value.as(StringLiteralExprSyntax.self) { return [literal] }
        if let cast = value.as(AsExprSyntax.self) { return keyLiterals(cast.expression) }
        if let ternary = value.as(TernaryExprSyntax.self) { return keyLiterals(ternary.thenExpression) + keyLiterals(ternary.elseExpression) }
        if let infix = value.as(InfixOperatorExprSyntax.self) {
            return infix.operator.trimmedDescription == "??" ? keyLiterals(infix.leftOperand) + keyLiterals(infix.rightOperand) : []
        }
        guard let elements = value.as(SequenceExprSyntax.self)?.elements else { return [] }
        // Unfolded, what comes before `? …` is a condition.
        let choices = elements.compactMap { $0.as(UnresolvedTernaryExprSyntax.self)?.thenExpression }
        let rest = elements.reversed().prefix { !$0.is(UnresolvedTernaryExprSyntax.self) }.reversed()
        let isValue = rest.allSatisfy { $0.as(BinaryOperatorExprSyntax.self).map { $0.operator.text == "??" } ?? true }
        return choices.flatMap(keyLiterals) + (isValue ? rest.flatMap(keyLiterals) : [])
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let first = node.arguments.first, let type = Self.typeWithDefaultValue(node) {
            for shape in Self.keyLiterals(first.expression).compactMap(SwiftScanner.keyShape) { keysWithDefault[shape, default: []].insert(type) }
        }
        return .visitChildren
    }

    override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        for built in SwiftScanner.builtTexts(of: node) {
            if built.isComplete { literals.insert(ByteKey(built.text)) } else { prefixKeys.insert(ByteKey(built.text)) }
        }
        if let value = node.representedLiteralValue {
            literals.insert(ByteKey(value))
        } else if node.segments.contains(where: { $0.is(ExpressionSegmentSyntax.self) }), let shape = SwiftScanner.keyShape(of: node) {
            shapes.insert(shape)
        }
        return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        noteReference(node.baseName.text, node: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        noteReference(node.declName.baseName.text, node: Syntax(node))
        return .visitChildren
    }

    private func noteReference(_ name: String, node: Syntax) {
        identifiers.insert(name)
        if let member = node.parent?.as(MemberAccessExprSyntax.self), member.base?.id == node.id {
            // `issue.warningMessage`: count the member, not the base.
            return
        }
        // A called function (`warningMessage()`) is used where its call is.
        var use = node
        if let call = node.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == node.id { use = Syntax(call) }
        var counts = references[name] ?? (0, 0)
        counts.total += 1
        if Self.isInsideLoggingArgument(use) { counts.logging += 1 }
        references[name] = counts
    }

    /// Whether the expression is (part of) an argument of a logging call within the same statement.
    static func isInsideLoggingArgument(_ node: Syntax) -> Bool {
        var current = node
        while let parent = current.parent {
            if parent.is(CodeBlockItemSyntax.self) || parent.is(ClosureExprSyntax.self) || parent.is(MemberBlockItemSyntax.self) {
                return false
            }
            if let argument = parent.as(LabeledExprSyntax.self),
                let call = argument.parent?.parent?.as(FunctionCallExprSyntax.self), ProjectIndex.isLoggingCall(call)
            {
                return true
            }
            current = parent
        }
        return false
    }

    static func enclosingTypeName(of node: Syntax) -> String? {
        ProjectIndex.enclosingTypeName(of: node, extensionName: { $0.trimmedDescription.split(separator: ".").last.map(String.init) })
    }
}

extension ProjectIndex {
    /// The nearest enclosing struct/class/enum/actor/extension name for `node`, or nil at top level.
    /// `extensionName` renders an extension's extended type (full description or last component).
    static func enclosingTypeName(of node: Syntax, extensionName: (TypeSyntax) -> String?) -> String? {
        var current = node.parent
        while let candidate = current {
            if let decl = candidate.as(StructDeclSyntax.self) { return decl.name.text }
            if let decl = candidate.as(ClassDeclSyntax.self) { return decl.name.text }
            if let decl = candidate.as(EnumDeclSyntax.self) { return decl.name.text }
            if let decl = candidate.as(ActorDeclSyntax.self) { return decl.name.text }
            if let decl = candidate.as(ExtensionDeclSyntax.self) { return extensionName(decl.extendedType) }
            current = candidate.parent
        }
        return nil
    }
}
