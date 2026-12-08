import Foundation
import Grammar
import IncrementalParsing
import LanguageTooling
import Lexer
import LL_Parsing
import Parser

/// The initial profile is intentionally smaller than Asciidoctor. No includes,
/// macros, raw HTML or executable source blocks are evaluated by this provider.
public struct AsciiDocProvider: LanguageToolingProvider {
    public init() {}
    public let descriptor = LanguageProviderDescriptor(id: "asciidoc", displayName: "AsciiDoc",
        fileExtensions: ["adoc", "asciidoc", "asc"], distribution: .externalLanguageKit,
        capabilities: [.syntaxHighlighting, .incrementalAnalysis, .diagnostics, .recovery, .preview])
    public func makeToolingSession() -> any LanguageToolingSession { AsciiDocSession() }
    public static func recoveryReplacement(for action: LanguageProviderRecoveryAction) -> String? {
        guard case .insert(let spelling, _) = action else { return nil }
        return ["*", "_", "`", "]", "----\n", "\n----\n", "....\n", "\n....\n",
                "----\r\n", "\r\n----\r\n", "....\r\n", "\r\n....\r\n"].contains(spelling) ? spelling : nil
    }
}

/// Both the editor service and preview use this same grammar/CST projection.
/// Parser trees keep their source buffers inside the native LL session. Only
/// UTF-16 ranges and immutable HTML leave this actor.
public actor AsciiDocSession: LanguageToolingSession {
    private let blocks = AsciiDocGrammar("AsciiDoc")
    private let inline = AsciiDocGrammar("AsciiDocInline")
    private var lexer: GrammarIncrementalTokenizer
    private var parsing = LLParseSession()
    private var previous: SourceSnapshot?
    private var cachedHTML = ""
    private var inlineCache: [Data: InlineProjection] = [:]

    public init() { lexer = blocks.makeLexer() }

    public func analyze(_ snapshot: SourceSnapshot, change: SourceChange?) async throws -> LanguageProviderAnalysis {
        if let change, change.after != snapshot { throw LanguageProviderError.inconsistentChange }
        let lexed = lexer.tokenize(snapshot: snapshot, change: change)
        let stream = AsciiDocTokenStream(source: snapshot.text, tokens: lexed.output.tokens, terminals: blocks.terminals)
        let parsed = parsing.parse(parser: blocks.parser, stream: stream, boundaries: [
            blocks.boundary("Listing", "FENCE", "FENCE", sync: ["HEADING"]),
            blocks.boundary("Literal", "DOTS", "DOTS", sync: ["HEADING"]),
        ])
        var diagnostics = blocks.diagnostics(parsed, source: snapshot.text, prefix: "block")
        var repairs = blocks.repairs(parsed, stream: stream, source: snapshot.text, prefix: "block")
        var tokens: [LanguageProviderToken] = []
        var html: [String] = []
        var nextCache: [Data: InlineProjection] = [:]
        let source = snapshot.text as NSString
        var previousParagraphEnd: Int?
        // Block nodes are discovered from the actual LL tree, never by an
        // independent regex splitter. Leaf ranges remain tied to original text.
        var tokenCursor = 0
        var sourceCursor = 0
        let lineMap = SourceLineMap(snapshot.text)
        for (kind, range) in AsciiDocGrammar.nodes(named: "Block", in: parsed.tree, source: snapshot.text) {
            let text = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
            // Recovery may skip malformed input. Never silently remove it from
            // preview: uncovered source remains escaped literal text.
            if sourceCursor < range.lowerBound {
                html.append("<p>" + AsciiDocGrammar.escape(source.substring(with: NSRange(location: sourceCursor, length: range.lowerBound - sourceCursor))) + "</p>")
            }
            sourceCursor = range.upperBound
            while tokenCursor < lexed.output.tokens.count && lexed.output.tokens[tokenCursor].range.lowerBound < range.lowerBound { tokenCursor += 1 }
            let lower = tokenCursor
            while tokenCursor < lexed.output.tokens.count && lexed.output.tokens[tokenCursor].range.lowerBound < range.upperBound { tokenCursor += 1 }
            let lines = lexed.output.tokens[lower..<tokenCursor]
            let anchor = lineMap.position(of: range.lowerBound).line + 1
            let attribute = " data-source-line=\"\(anchor)\""
            if ["Listing", "Literal", "SourceBlock"].contains(kind) {
                let opening = lines.first { ["FENCE", "DOTS"].contains($0.kind) }
                let markers = lines.filter { $0.kind == opening?.kind }
                let start = opening?.range.upperBound ?? range.lowerBound
                let end = markers.last.flatMap { $0.range.lowerBound >= start ? $0.range.lowerBound : nil } ?? range.upperBound
                let body = source.substring(with: NSRange(location: start, length: max(0, end - start)))
                html.append("<pre\(attribute)><code>\(AsciiDocGrammar.escape(body))</code></pre>")
                tokens.append(.init(range: .init(range.lowerBound, range.upperBound), classification: "code"))
                continue
            }
            if ["Attribute", "Comment"].contains(kind) {
                tokens.append(.init(range: .init(range.lowerBound, range.upperBound), classification: kind == "Comment" ? "comment" : "keyword"))
                continue
            }
            if kind == "Blank" { continue }
            if kind == "Unsupported" {
                diagnostics.append(.init(id: "asciidoc.profile.\(range.lowerBound)", severity: .information,
                    message: "Outside the initial AsciiDoc profile; preserved as literal text", range: .init(range.lowerBound, range.upperBound)))
                html.append("<p\(attribute)>\(AsciiDocGrammar.escape(text))</p>")
                continue
            }
            let line = text.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            let prefix: Int
            let tag: String
            if kind == "Heading" {
                let level = line.prefix(while: { $0 == "=" }).count
                prefix = line.prefix(while: { $0 == "=" || $0 == " " || $0 == "\t" }).utf16.count
                tag = "h\(min(6, level))"
            } else if kind == "Item" {
                prefix = (line.firstIndex(where: { $0 == " " || $0 == "\t" }).map { line[..<$0].utf16.count } ?? 1) + 1
                tag = "li"
            } else { prefix = 0; tag = "p" }
            let body = (line as NSString).substring(from: min(prefix, line.utf16.count))
            // Swift String equality normalizes Unicode. Cache exact UTF-8 so a
            // different spelling cannot reuse stale UTF-16 projection ranges.
            let key = Data(body.utf8)
            let projection = inlineCache[key] ?? inline.projectInline(body)
            nextCache[key] = projection
            let listAttribute = kind == "Item" ? " data-list=\"\(line.hasPrefix("*") ? "ul" : "ol")\"" : ""
            if kind == "Paragraph", previousParagraphEnd == range.lowerBound, let last = html.indices.last {
                html[last] = String(html[last].dropLast(4)) + "\n" + projection.html + "</p>"
            } else { html.append("<\(tag)\(attribute)\(listAttribute)>\(projection.html)</\(tag)>") }
            previousParagraphEnd = kind == "Paragraph" ? range.upperBound : nil
            let base = range.lowerBound + prefix
            tokens += projection.tokens.map { .init(range: .init($0.range.location + base, $0.range.upperBound + base), classification: $0.classification) }
            if kind == "Heading" || kind == "Item" {
                tokens.append(.init(range: .init(range.lowerBound, range.upperBound), classification: kind == "Heading" ? "heading" : "listMarker"))
            }
            diagnostics += projection.diagnostics.map {
                .init(id: "inline.\(base).\($0.id)", severity: $0.severity, message: $0.message,
                    range: .init($0.range.location + base, $0.range.upperBound + base), expected: $0.expected)
            }
            repairs += projection.repairs.compactMap { edit in
                guard case .insert(let spelling, let offset) = edit.action else { return nil }
                return .init(action: .insert(terminal: spelling, atUTF16Offset: offset + base),
                    diagnosticID: edit.diagnosticID.map { "inline.\(base).\($0)" })
            }
        }
        if sourceCursor < source.length {
            html.append("<p>" + AsciiDocGrammar.escape(source.substring(from: sourceCursor)) + "</p>")
        }
        // Adjacent list-item blocks become a legal flat list in the preview.
        // Nested list structure is deferred; flat ordered/bullet lists retain
        // their distinct meaning, including transitions between list kinds.
        var output = ""
        var inList: String?
        for part in html {
            let item = part.hasPrefix("<li ")
            let list = item ? (part.contains("data-list=\"ol\"") ? "ol" : "ul") : nil
            if inList != list {
                if let inList { output += "</\(inList)>" }
                if let list { output += "<\(list)>" }
                inList = list
            }
            output += part
        }
        if let inList { output += "</\(inList)>" }
        cachedHTML = output
        inlineCache = nextCache
        previous = snapshot
        diagnostics += lexed.output.diagnostics.map { .init(id: "asciidoc.lex.\($0.range.lowerBound)", severity: .warning,
            message: $0.message, range: .init($0.range.lowerBound, $0.range.upperBound)) }
        return .init(languageID: "asciidoc", revision: snapshot.revision, tokens: tokens,
            diagnostics: diagnostics, recoveryEdits: repairs, operations: [
                .init(operation: "lexing", evidence: .init(strategy: lexed.metrics.incremental ? .incremental : .full,
                    measurements: [.init(dimension: .tokens, reused: lexed.metrics.reusedPrefixTokenCount + lexed.metrics.reusedSuffixTokenCount,
                        rebuilt: lexed.metrics.generatedTokenCount, strategy: "restart-and-converge")])),
                .init(operation: "parsing", evidence: .init(strategy: parsing.metrics.reusedRules > 0 ? .incremental : .full,
                    measurements: [.init(dimension: .init(rawValue: "predictiveRules"), reused: parsing.metrics.reusedRules,
                        rebuilt: parsing.metrics.rebuiltRules, strategy: "native-ll-rules")]))
            ])
    }

    public func previewHTML(_ snapshot: SourceSnapshot) async throws -> String? {
        if previous?.revision != snapshot.revision || previous?.text.utf8.elementsEqual(snapshot.text.utf8) != true {
            _ = try await analyze(snapshot, change: nil)
        }
        return cachedHTML
    }

    public func html(for source: String) async throws -> String {
        if previous?.text.utf8.elementsEqual(source.utf8) == true { return cachedHTML }
        let snapshot = SourceSnapshot(text: source, revision: .init((previous?.revision.rawValue ?? 0) + 1))
        let change = try previous.map {
            try SourceEdit(baseRevision: $0.revision, range: .init(location: 0, length: $0.utf16Count), replacement: source).applying(to: $0)
        }
        _ = try await analyze(snapshot, change: change)
        return cachedHTML
    }
}
