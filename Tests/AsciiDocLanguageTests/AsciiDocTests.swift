import Foundation
import Testing
import IncrementalParsing
import LanguageTooling
@testable import AsciiDocLanguage

struct AsciiDocTests {
    @Test func commonProfileUsesNativeGrammarAndSafePreview() async throws {
        let source = "= Title 😀\n:author: Uffe\n\nA *strong* _quiet_ `code` https://example.test[link].\n\n* First\n* Second\n\n[source,swift]\n----\nlet x = \"<script>\"\n= not a heading\n----\n\n....\n*not bold*\n....\n"
        let session = AsciiDocSession()
        let analysis = try await session.analyze(.init(text: source, revision: .init(1)), change: nil)
        #expect(analysis.diagnostics.isEmpty)
        let html = try await session.html(for: source)
        #expect(html.contains("<h1 data-source-line=\"1\">Title 😀</h1>"))
        #expect(html.contains("<strong>strong</strong>"))
        #expect(html.contains("<em>quiet</em>"))
        #expect(html.contains("<code>code</code>"))
        #expect(html.contains("href=\"https://example.test\""))
        #expect(html.contains("<ul><li"))
        #expect(!html.contains(":author:"))
        #expect(html.contains("&lt;script&gt;"))
        #expect(html.contains("= not a heading"))
        #expect(html.contains("*not bold*"))
        #expect(!html.contains("<strong>not bold"))
    }
    @Test func missingDelimitersGiveLinkedApplicableRepairs() async throws {
        for source in ["Text *unfinished\n", "Text _unfinished\n", "Text `unfinished\n", "https://example.test[unfinished\n", "----\ncode\n", "....\nliteral\n"] {
            let session = AsciiDocSession()
            let result = try await session.analyze(.init(text: source, revision: .init(1)), change: nil)
            #expect(!result.diagnostics.isEmpty, "\(source)")
            #expect(!result.recoveryEdits.isEmpty, "\(source)")
            var fixed = source
            for edit in result.recoveryEdits.sorted(by: { $0.range.location > $1.range.location }) {
                #expect(result.diagnostics.contains { $0.id == edit.diagnosticID })
                if case .insert(let literal, let offset) = edit.action {
                    #expect(AsciiDocProvider.recoveryReplacement(for: edit.action) == literal)
                    fixed = (fixed as NSString).replacingCharacters(in: .init(location: offset, length: 0), with: literal)
                }
            }
            let checked = try await AsciiDocSession().analyze(.init(text: fixed, revision: .init(2)), change: nil)
            #expect(checked.diagnostics.isEmpty, "\(fixed): \(checked.diagnostics)")
        }
    }
    @Test func unclosedBlockRecoversBeforeFollowingHeadingAndMatchedBlockIsOpaque() async throws {
        let broken = "----\ncode\n== Surviving heading\nParagraph\n"
        let session = AsciiDocSession()
        let result = try await session.analyze(.init(text: broken, revision: .init(1)), change: nil)
        #expect(!result.recoveryEdits.isEmpty)
        #expect(try await session.html(for: broken).contains("<h2"))
        let matched = broken + "----\n"
        let matchedSession = AsciiDocSession()
        #expect(try await matchedSession.analyze(.init(text: matched, revision: .init(1)), change: nil).diagnostics.isEmpty)
        #expect(!(try await matchedSession.html(for: matched)).contains("<h2"))
    }
    @Test func unsupportedDirectivesRemainLiteralAndCannotExecute() async throws {
        let source = "include::/etc/passwd[]\n<script>alert(1)</script>\nimage::https://example.test/tracker[]\n"
        let session = AsciiDocSession()
        let result = try await session.analyze(.init(text: source, revision: .init(1)), change: nil)
        #expect(result.diagnostics.contains { $0.severity == .information })
        let html = try await session.html(for: source)
        #expect(html.contains("include::/etc/passwd[]"))
        #expect(html.contains("&lt;script&gt;"))
        #expect(!html.contains("<img"))
        #expect(result.recoveryEdits.isEmpty)
    }
    @Test func nativeLexerAndLLReuseSurviveLocalEdits() async throws {
        let session = AsciiDocSession()
        let first = SourceSnapshot(text: "= Heading\n\nParagraph one\n\nParagraph two\n", revision: .init(1))
        _ = try await session.analyze(first, change: nil)
        let range = (first.text as NSString).range(of: "one")
        let change = try SourceEdit(baseRevision: first.revision, range: .init(location: range.location, length: range.length), replacement: "changed").applying(to: first)
        let result = try await session.analyze(change.after, change: change)
        #expect(result.evidence(for: "lexing")?.strategy == .incremental)
        #expect(result.evidence(for: "parsing")?.strategy == .incremental)
    }
    @Test func seededInsertDeleteCampaignMatchesFreshTokensRepairsAndPreview() async throws {
        let session = AsciiDocSession()
        var snapshot = SourceSnapshot(text: "= Title 😀\r\n\r\n* Item\r\n\r\n[source,swift]\r\n----\r\nlet x = 1\r\n----\r\n\r\nA *bold* paragraph\r\n", revision: .init(1))
        _ = try await session.analyze(snapshot, change: nil)
        var seed: UInt64 = 0xAD0C
        func next(_ limit: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1; return Int((seed >> 16) % UInt64(limit)) }
        let insertions = ["", "x", "😀", "\r\n", "\n", "----\n", "*", "_", "`", "[", "]", "= "]
        for _ in 0..<100 {
            let boundaries = Array(snapshot.text.indices) + [snapshot.text.endIndex]
            let start = next(boundaries.count), end = min(boundaries.count - 1, start + next(3))
            let lower = boundaries[start].utf16Offset(in: snapshot.text), upper = boundaries[end].utf16Offset(in: snapshot.text)
            let change = try SourceEdit(baseRevision: snapshot.revision, range: .init(location: lower, length: upper - lower), replacement: insertions[next(insertions.count)]).applying(to: snapshot)
            let result = try await session.analyze(change.after, change: change)
            let freshSession = AsciiDocSession()
            let fresh = try await freshSession.analyze(change.after, change: nil)
            #expect(result.tokens == fresh.tokens)
            #expect(result.diagnostics == fresh.diagnostics)
            #expect(result.recoveryEdits == fresh.recoveryEdits)
            #expect(try await session.html(for: change.after.text) == freshSession.html(for: change.after.text))
            #expect(result.tokens.allSatisfy { $0.range.location >= 0 && $0.range.upperBound <= change.after.utf16Count })
            snapshot = change.after
        }
    }
}


extension AsciiDocTests {
    @Test func exactUnicodeSpellingCannotReuseStaleInlineRanges() async throws {
        let session = AsciiDocSession()
        let before = SourceSnapshot(text: "*é*\n", revision: .init(1))
        _ = try await session.analyze(before, change: nil)
        let change = try SourceEdit(baseRevision: before.revision, range: .init(location: 0, length: before.utf16Count), replacement: "*e\u{0301}*\n").applying(to: before)
        let result = try await session.analyze(change.after, change: change)
        let fresh = try await AsciiDocSession().analyze(change.after, change: nil)
        #expect(result.tokens == fresh.tokens)
        let html = try await session.html(for: change.after.text)
        #expect(html.utf8.elementsEqual("<p data-source-line=\"1\"><strong>e\u{0301}</strong></p>".utf8))
    }
    @Test func opaqueDelimitersWrappedParagraphsAndIdentifiersRemainCorrect() async throws {
        let source = "....\n----\n= literal heading\n....\n\n----\n....\n== source heading\n----\n\nmy_var and 2*3 stay plain\nwrapped paragraph continues\n\n. First\n. Second\n"
        let session = AsciiDocSession()
        let result = try await session.analyze(.init(text: source, revision: .init(1)), change: nil)
        #expect(result.diagnostics.isEmpty)
        let html = try await session.html(for: source)
        #expect(!html.contains("<h1"))
        #expect(!html.contains("<h2"))
        #expect(!html.contains("<em>"))
        #expect(!html.contains("<strong>"))
        #expect(html.contains("my_var and 2*3 stay plain\nwrapped paragraph continues</p>"))
        #expect(html.contains("<ol>"))
    }
}


extension AsciiDocTests {
    @Test func protocolPreviewAndUnsupportedFormattingPreserveSource() async throws {
        let provider = AsciiDocProvider()
        #expect(provider.descriptor.capabilities.contains(.preview))
        let session = provider.makeToolingSession()
        let snapshot = SourceSnapshot(text: "**outside profile** and __literal__\n`**code**`\nUnicode separator: \u{2028}\n", revision: .init(7))
        let result = try await session.analyze(snapshot, change: nil)
        #expect(result.recoveryEdits.isEmpty)
        #expect(result.diagnostics.allSatisfy { $0.severity == .information })
        let html = try #require(try await session.previewHTML(snapshot))
        #expect(html.contains("**outside profile**"))
        #expect(html.contains("__literal__"))
        #expect(html.contains("<code>**code**</code>"))
        #expect(html.contains("\u{2028}"))
    }
}
