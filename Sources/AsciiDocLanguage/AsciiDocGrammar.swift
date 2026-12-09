import Foundation
import Grammar
import IncrementalParsing
import LanguageTooling
import Lexer
import LL_Parsing
import Parser

/// This adapter only loads executable grammar artifacts and projects their
/// native trees/recovery data. It contains no predictive parsing algorithm.
final class AsciiDocGrammar {
    let parser: LLParser
    let terminals: [String: Terminal]
    let specification: LexicalSpecification
    init(_ resource: String) {
        do {
            // SwiftPM builds use a command-line resource layout. Installed Apple apps
            // carry package bundles in their resource directory instead.
            let packaged = Bundle.main.resourceURL?.appendingPathComponent("AsciiDoc-LanguageKit_AsciiDocLanguage.bundle")
            let resources = packaged.flatMap(Bundle.init(url:)) ?? Bundle.module
            let url = resources.url(forResource: resource, withExtension: "grammar")!
            let reader = GrammarParser(grammar: try String(contentsOf: url, encoding: .utf8), reportsDiagnostics: false)
            let syntax = reader.parse()
            precondition(reader.diagnostics.isEmpty, "Invalid bundled \(resource) grammar: \(reader.diagnostics)")
            let lowered = StandardNotation().rewriteToStandardNotation(syntax: syntax)
            let grammar = Grammar(productions: lowered.0, start: .init(name: lowered.start), lexicalTokens: lowered.lexical)
            parser = LLParser(grammar: grammar)
            terminals = grammar.lexicalTokens
            specification = reader.lexicalSpecification
        } catch { preconditionFailure("Cannot load bundled AsciiDoc grammar: \(error)") }
    }
    func makeLexer() -> GrammarIncrementalTokenizer {
        do { return RestartAndConvergeTokenizer(scanner: try GrammarDrivenLexer(specification: specification, restartPolicy: .lineStart)) }
        catch { preconditionFailure("Invalid bundled lexical definition: \(error)") }
    }
    func boundary(_ scope: String, _ opening: String, _ closing: String, sync: [String] = []) -> LLRecoveryBoundary {
        .init(scope: .init(name: scope), opening: terminals[opening]!, closing: terminals[closing]!,
              synchronization: sync.compactMap { terminals[$0] } + [.meta(.eof)])
    }
    func diagnostics(_ result: LLParseResult, source: String, prefix: String) -> [LanguageProviderDiagnostic] {
        result.diagnostics.enumerated().map { index, diagnostic in
            let range = diagnostic.range.map { NSRange($0, in: source) } ?? NSRange(location: source.utf16.count, length: 0)
            let labels = ["STAR": "'*'", "UNDER": "'_'", "TICK": "'`'", "CLOSE": "']'",
                          "FENCE": "'----'", "DOTS": "'....'", "TEXT": "text", "HEADING": "a heading",
                          "SOURCE": "a source-block declaration", "ATTRIBUTE": "a document attribute",
                          "ITEM": "a list item", "BLANK": "a blank line", "COMMENT": "a comment"]
            let expected = diagnostic.expected.map { terminal in
                labels[terminals.first(where: { $0.value == terminal })?.key ?? ""] ?? "valid content"
            }
            return .init(id: "\(prefix).\(index)", severity: .warning,
                message: "Incomplete AsciiDoc construct; expected " + expected.joined(separator: ", "),
                range: .init(location: range.location, length: range.length), expected: expected)
        }
    }
    func repairs(_ result: LLParseResult, stream: AsciiDocTokenStream, source: String, prefix: String) -> [LanguageProviderRecoveryEdit] {
        let literals = ["FENCE": "----", "DOTS": "....", "STAR": "*", "UNDER": "_", "TICK": "`", "CLOSE": "]"]
        return result.recoveryEdits.compactMap { repair in
            guard case .insert(let terminal, let position) = repair, stream.tokens.indices.contains(position),
                  let category = terminals.first(where: { $0.value == terminal })?.key,
                  var spelling = literals[category] else { return nil }
            let offset = stream.tokens[position].range.lowerBound
            let index = result.diagnostics.firstIndex { issue in
                let location = issue.range.map { NSRange($0, in: source).location } ?? source.utf16.count
                return location == offset && issue.expected.contains(terminal)
            }
            guard let index else { return nil }
            if category == "FENCE" || category == "DOTS" {
                let text = source as NSString
                let newline = source.contains("\r\n") ? "\r\n" : "\n"
                let needsBreak = offset > 0 && ![10, 13].contains(text.character(at: offset - 1))
                spelling = (needsBreak ? newline : "") + spelling + newline
            }
            return .init(action: .insert(terminal: spelling, atUTF16Offset: offset), diagnosticID: "\(prefix).\(index)")
        }
    }

    /// Iterative traversal avoids adding a host recursion limit to LL's trees.
    /// A selected rule is a projection unit: do not also emit its descendants.
    static func nodes(named name: String, in tree: ParseTree?, source: String) -> [(String, Range<Int>)] {
        var stack = tree.map { [$0] } ?? []
        var result: [(String, Range<Int>)] = []
        while let node = stack.popLast() {
            guard case .node(let rule, let children) = node else { continue }
            if rule.name == name {
                var leaves = children
                var start: Int?, end: Int?
                while let child = leaves.popLast() {
                    switch child {
                    case .node(_, let nested): leaves += nested
                    case .leaf(let range):
                        guard !range.isEmpty else { continue }
                        let ns = NSRange(range, in: source)
                        start = min(start ?? ns.location, ns.location)
                        end = max(end ?? NSMaxRange(ns), NSMaxRange(ns))
                    case .empty: break
                    }
                }
                if let start, let end {
                    let kind = children.compactMap { child -> String? in
                        if case .node(let kind, _) = child { return kind.name }; return nil
                    }.first ?? name
                    result.append((kind, start..<end))
                }
            } else { stack += children.reversed() }
        }
        return result
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    func projectInline(_ source: String) -> InlineProjection {
        var lexer = makeLexer()
        let lexed = lexer.tokenize(snapshot: .init(text: source, revision: .init(1)), change: nil)
        let stream = AsciiDocTokenStream(source: source, tokens: lexed.output.tokens, terminals: terminals)
        var session = LLParseSession()
        let parsed = session.parse(parser: parser, stream: stream, boundaries: [boundary("Strong", "STAR", "STAR"),
            boundary("Emphasis", "UNDER", "UNDER"), boundary("Code", "TICK", "TICK"), boundary("Link", "LINK_START", "CLOSE")])
        let text = source as NSString
        var html = "", cursor = 0
        var tokens: [LanguageProviderToken] = []
        var notices: [LanguageProviderDiagnostic] = []
        for (kind, range) in Self.nodes(named: "Part", in: parsed.tree, source: source) {
            if range.lowerBound > cursor { html += Self.escape(text.substring(with: NSRange(location: cursor, length: range.lowerBound - cursor))) }
            let raw = text.substring(with: NSRange(location: range.lowerBound, length: range.count))
            var body = raw
            if ["Strong", "Emphasis", "Code"].contains(kind) {
                let marker: Character = kind == "Strong" ? "*" : kind == "Emphasis" ? "_" : "`"
                body = String(raw.dropFirst())
                if body.last == marker { body.removeLast() }
                let tag = kind == "Strong" ? "strong" : kind == "Emphasis" ? "em" : "code"
                html += "<\(tag)>\(Self.escape(body))</\(tag)>"
                tokens.append(.init(range: .init(range.lowerBound, range.upperBound), classification: kind == "Strong" ? "strong" : kind == "Emphasis" ? "emphasis" : "code"))
            } else if kind == "Link", let open = raw.firstIndex(of: "[") {
                let target = String(raw[..<open]).replacingOccurrences(of: "link:", with: "", options: .anchored)
                var label = String(raw[raw.index(after: open)...]); if label.last == "]" { label.removeLast() }
                // Only HTTP(S) enters an href. No source HTML or script scheme
                // is trusted, even when a caller bypasses the editor's CSP.
                if let url = URL(string: target), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
                    html += "<a href=\"\(Self.escape(target))\">\(Self.escape(label.isEmpty ? target : label))</a>"
                } else { html += Self.escape(raw) }
                tokens.append(.init(range: .init(range.lowerBound, range.upperBound), classification: "link"))
            } else {
                html += Self.escape(raw)
                if raw == "**" || raw == "__" {
                    notices.append(.init(id: "profile.\(range.lowerBound)", severity: .information,
                        message: "Unconstrained formatting is outside the initial AsciiDoc profile", range: .init(range.lowerBound, range.upperBound)))
                }
            }
            cursor = range.upperBound
        }
        if cursor < text.length { html += Self.escape(text.substring(from: cursor)) }
        return .init(html: html, tokens: tokens, diagnostics: diagnostics(parsed, source: source, prefix: "syntax") + notices,
                     repairs: repairs(parsed, stream: stream, source: source, prefix: "syntax"))
    }
}

struct InlineProjection {
    let html: String
    let tokens: [LanguageProviderToken]
    let diagnostics: [LanguageProviderDiagnostic]
    let repairs: [LanguageProviderRecoveryEdit]
}

struct AsciiDocTokenStream: TokenStream {
    let source: String
    let tokens: [GrammarLexicalToken]
    let terminals: [String: Terminal]
    private let categories: [String]

    init(source: String, tokens: [GrammarLexicalToken], terminals: [String: Terminal]) {
        self.source = source; self.tokens = tokens; self.terminals = terminals
        var active: String?
        var remaining = ["FENCE": tokens.filter { $0.kind == "FENCE" }.count,
                         "DOTS": tokens.filter { $0.kind == "DOTS" }.count]
        categories = tokens.map { token in
            // Mirror the native recovery policy only for lexical opacity: an
            // unmatched scope ends before a heading, so later blocks remain
            // eligible for their own delimiter pairing.
            if token.kind == "HEADING", let scope = active, remaining[scope] == 0 { active = nil }
            if remaining[token.kind] != nil { remaining[token.kind]! -= 1 }
            guard ["FENCE", "DOTS"].contains(token.kind) else { return token.kind }
            if let current = active {
                if current == token.kind { active = nil; return token.kind }
                // A different delimiter inside a literal/source block is data.
                // Keep it out of the other recovery boundary's pairing index.
                return "TEXT"
            }
            active = token.kind
            return token.kind
        }
    }
    var count: Int { tokens.count }
    func terminal(at position: Int) -> (terminal: Terminal, range: Range<String.Index>) {
        let token = tokens[position]
        return (token.isEndOfInput ? .meta(.eof) : terminals[categories[position]]!,
            String.Index(utf16Offset: token.range.lowerBound, in: source)..<String.Index(utf16Offset: token.range.upperBound, in: source))
    }
}
