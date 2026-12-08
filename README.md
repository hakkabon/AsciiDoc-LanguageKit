# AsciiDoc-LanguageKit

A grammar-native AsciiDoc authoring profile for language-service consumers. Swift 6.1; macOS 13 and iOS 16. ModEdit is a consumer, never a dependency.

## Initial profile

- ATX headings (`= Title` through six levels), paragraphs and flat lists.
- Document attributes (`:name: value`) retained in source and omitted from preview; attribute substitution is deferred.
- Constrained, single-level `*strong*`, `_emphasis_` and backtick monospace.
- HTTP(S) links with bracketed labels (`https://example.test[Label]` or `link:https://example.test[Label]`).
- Four-dash listing blocks, optional `[source,language]`, and four-dot literal blocks. Their contents are opaque to inline styling.
- Line comments beginning `//`.

This is not complete Asciidoctor compatibility. Tables, nested lists, includes, images, conditionals, alternate delimiter lengths, unconstrained/nested inline formatting and attribute expansion are deferred. Recognized unsupported directives receive information notices and remain escaped literal text. No file includes, executable macros or raw source HTML are evaluated.

## Shared machinery

`Resources/AsciiDoc.grammar` and `AsciiDocInline.grammar` contain executable lexical and BNF definitions read by Grammar. Lexer performs restart-and-converge tokenization. LL-Parsing builds the trees, reuses accepted rules and owns delimiter recovery. The kit adapts those trees to highlighting, safe HTML and linked recovery edits through Language-Tooling.

`AsciiDocProvider` is the source-language service. `AsciiDocSession.html(for:)` serves preview/export from the same grammar and recovery policy. Both retain native block-parser/lexer sessions. Inline projections are cached by exact current block content; block traversal and source relocation remain linear work. The initial editor presentation is source editing plus a rendered preview, not hybrid rendered editing.

Run `swift test --jobs 2`. The tests cover normal syntax, incomplete typing, safe preview, recovery before a following heading, applicable fixes, native reuse evidence and seeded incremental-versus-fresh edits. Human-readable fixtures live under `Tests/Fixtures`.
