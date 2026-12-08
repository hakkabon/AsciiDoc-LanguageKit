// swift-tools-version: 6.1
import PackageDescription

let package = Package(name: "AsciiDoc-LanguageKit", platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "AsciiDocLanguage", targets: ["AsciiDocLanguage"])],
    dependencies: [
        .package(url: "https://github.com/hakkabon/Grammar.git", .upToNextMinor(from: "0.9.1")),
        .package(url: "https://github.com/hakkabon/Lexer.git", .upToNextMinor(from: "0.12.2")),
        .package(url: "https://github.com/hakkabon/Parser.git", .upToNextMinor(from: "0.12.1")),
        .package(url: "https://github.com/hakkabon/LL-Parsing.git", .upToNextMinor(from: "0.5.4")),
        .package(url: "https://github.com/hakkabon/Incremental-Parsing.git", .upToNextMinor(from: "0.33.0")),
        .package(url: "https://github.com/hakkabon/Language-Tooling.git", .upToNextMinor(from: "0.10.5")),
    ], targets: [.target(name: "AsciiDocLanguage", dependencies: [
        .product(name: "Grammar", package: "Grammar"), .product(name: "Lexer", package: "Lexer"),
        .product(name: "Parser", package: "Parser"), .product(name: "LL-Parsing", package: "LL-Parsing"),
        .product(name: "IncrementalParsing", package: "Incremental-Parsing"),
        .product(name: "LanguageTooling", package: "Language-Tooling"),
    ], resources: [.process("Resources")]),
    .testTarget(name: "AsciiDocLanguageTests", dependencies: ["AsciiDocLanguage",
        .product(name: "IncrementalParsing", package: "Incremental-Parsing")])])
