import Foundation
import Testing

@testable import L10nCore

@Suite("Format specifiers, parity and masking")
struct FormatTests {
    @Test func parsesSpecifiers() {
        let tokens = FormatSpecifier.tokens(in: "%@ has %lld items (%.1f%%) %2$@ %#@files@ 100% sure")
        let kinds = tokens.map(\.kind)
        #expect(
            kinds == [
                .argument(index: 1, type: .object),
                .argument(index: 2, type: .integer),
                .argument(index: 3, type: .double),
                .percentLiteral,
                .argument(index: 2, type: .object),
                .substitution(name: "files", index: nil),
            ])
        #expect(FormatSpecifier.withPosition("%.1f", index: 3) == "%3$.1f")
        #expect(FormatSpecifier.stripPosition("%2$lld") == "%lld")
    }

    @Test func parityAllowsReorderingButNotRetyping() {
        #expect(FormatParity.problem(source: "%1$@ shared %2$lld files", target: "%2$lld Dateien von %1$@") == nil)
        #expect(FormatParity.problem(source: "%@ shared %lld files", target: "%2$lld Dateien von %1$@") == nil)
        #expect(FormatParity.problem(source: "%1$@ shared %2$lld files", target: "%@ hat %@ geteilt") != nil)
        #expect(FormatParity.problem(source: "Hello %@", target: "Hallo") != nil)
        #expect(FormatParity.problem(source: "Hello %@", target: "Hallo %1$@ %1$@") == nil, "repeating the same argument is fine")
        #expect(FormatParity.problem(source: "Hello %@", target: "Hallo %@ %@") != nil, "a second sequential %@ is a second argument")
        #expect(FormatParity.problem(source: "Hello %@", target: "Hallo %2$@") != nil)
        #expect(FormatParity.problem(source: "%@ %lld", target: "%2$lld %@") != nil, "mixing positional and sequential")
        #expect(FormatParity.problem(source: "%lld files", target: "One file", allowsOmission: true) == nil)
        #expect(FormatParity.problem(source: "%#@n@ left", target: "noch %#@n@") == nil)
        #expect(FormatParity.problem(source: "%#@n@ left", target: "noch %#@m@") != nil)
        #expect(FormatParity.problem(source: "%d", target: "%lld") == nil, "integer widths are compatible")
    }

    @Test func parityChecksExplicitNamedSubstitutionIndices() {
        let source = "%1$@ has %2$#@COUNT@"
        #expect(FormatParity.problem(source: source, target: "%1$@ hat %3$#@COUNT@") == "substitution COUNT uses argument 3 but the source uses 2")
        #expect(FormatParity.problem(source: source, target: "%1$@ hat %2$#@COUNT@ (%3$#@COUNT@)") == "substitution COUNT uses argument 3 but the source uses 2")
        #expect(FormatParity.problem(source: source, target: "%2$#@COUNT@ hat %1$@") == nil, "reordering keeps the index")
        #expect(FormatParity.problem(source: source, target: "%1$@ hat %#@COUNT@") == nil, "the index may be omitted")
        #expect(FormatParity.problem(source: "%1$@ has %#@COUNT@", target: "%1$@ hat %3$#@COUNT@") == "substitution COUNT uses argument 3 but the source has no explicit index")
    }

    @Test func maskRoundTripKeepsSequentialOrder() throws {
        let masked = MaskedText(source: "Hello %@, you have %lld new messages (100%%)")
        #expect(masked.text == "Hello ⟦1⟧, you have ⟦2⟧ new messages (100⟦%⟧)")
        #expect(try masked.unmask("Hallo ⟦1⟧, du hast ⟦2⟧ neue Nachrichten (100⟦%⟧)") == "Hallo %@, du hast %lld neue Nachrichten (100%%)")
    }

    @Test func maskRoundTripKeepsPositionalSubstitutions() throws {
        let masked = MaskedText(source: "%1$@ has %2$#@COUNT@")
        #expect(masked.text == "⟦1⟧ has ⟦@COUNT⟧")
        #expect(try masked.unmask(masked.text) == "%1$@ has %2$#@COUNT@")
        #expect(try masked.unmask("⟦1⟧ hat ⟦@COUNT⟧") == "%1$@ hat %2$#@COUNT@")

        let unindexedFirst = MaskedText(source: "%#@COUNT@ versus %2$#@COUNT@")
        #expect(unindexedFirst.text == "⟦@COUNT⟧ versus ⟦@COUNT#2⟧")
        #expect(try unindexedFirst.unmask(unindexedFirst.text) == "%#@COUNT@ versus %2$#@COUNT@")
        #expect(try unindexedFirst.unmask("⟦@COUNT#2⟧ versus ⟦@COUNT⟧") == "%2$#@COUNT@ versus %#@COUNT@")

    }

    @Test func unmaskEscapesRawPercentAndRejectsUnknownTokens() throws {
        let masked = MaskedText(source: "%lld%% done")
        #expect(try masked.unmask("⟦1⟧ % erledigt") == "%lld %% erledigt")
        #expect(throws: MaskedText.UnmaskError.self) { try masked.unmask("⟦3⟧ erledigt") }
        #expect(throws: MaskedText.UnmaskError.self) { try masked.unmask("⟦1 erledigt") }
        // Strings without arguments are never formatted; their % stays literal.
        #expect(try MaskedText(source: "100% secure").unmask("100 % sicher") == "100 % sicher")
    }
}
