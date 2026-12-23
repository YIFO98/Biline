#!/usr/bin/env swift
import CryptoKit
import Foundation

// CLI utility for generating Ed25519 update signing keys and signed `latest.json`
// update manifests for Biline releases.
//
// Usage:
//   swift scripts/update-tool.swift keygen [--json]
//   BILINE_UPDATE_PRIVATE_KEY=<b64> swift scripts/update-tool.swift manifest \
//     --version 0.1.0 --zip Biline-0.1.0.zip [--notes-file docs/release-notes/v0.1.0.md] \
//     [--base-url https://biline.duyifo.com] [--repo YIFO98/Biline] [--output latest.json] \
//     [--require-signature]
//   swift scripts/update-tool.swift verify --zip Biline-0.1.0.zip [--manifest latest.json] \
//     [--version 0.1.0] [--public-key <b64>]

struct ReleaseEntry: Codable {
    var version: String
    var publishedAt: String
    var notesZh: String
    var notesEn: String
    var primaryZipURL: String?
    var githubZipURL: String?
    var size: Int
    var sha256: String
    var ed25519: String?
}

struct ManifestDocument: Codable {
    var version: String
    var publishedAt: String
    var notesZh: String
    var notesEn: String
    var primaryZipURL: String?
    var githubZipURL: String?
    var size: Int
    var sha256: String
    var ed25519: String?
    var stable: ReleaseEntry?
    var beta: ReleaseEntry?
}

struct PartialFeed: Decodable {
    var stable: ReleaseEntry?
    var beta: ReleaseEntry?
}

enum ToolError: LocalizedError {
    case usage(String)
    case missingArgument(String)
    case invalidVersion(String)
    case invalidFile(String)
    case invalidPrivateKey
    case invalidPublicKey
    case signatureFailed(String)

    var errorDescription: String? {
        switch self {
        case .usage(let msg): return msg
        case .missingArgument(let flag): return "Missing required argument: \(flag)"
        case .invalidVersion(let v): return "Invalid semantic version: \(v)"
        case .invalidFile(let p): return "Cannot read file or file is empty: \(p)"
        case .invalidPrivateKey: return "BILINE_UPDATE_PRIVATE_KEY is not a valid base64 32-byte Ed25519 private key"
        case .invalidPublicKey: return "Provided public key is not a valid base64 32-byte Ed25519 public key"
        case .signatureFailed(let reason): return "Verification failed: \(reason)"
        }
    }
}

func canonicalPayload(version: String, sha256: String, size: Int) -> String {
    "biline-update-v1\n\(version)\n\(sha256.lowercased())\n\(size)"
}

func normalizeVersion(_ raw: String) throws -> (version: String, isPrerelease: Bool) {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if (text.hasPrefix("v") || text.hasPrefix("V")),
       let second = text.dropFirst().first,
       second.isASCII && second.isNumber {
        text.removeFirst()
    }
    if let plus = text.firstIndex(of: "+") {
        text = String(text[..<plus])
    }
    let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    let core = parts[0].split(separator: ".", omittingEmptySubsequences: false)
    guard core.count == 3,
          core.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) })
    else {
        throw ToolError.invalidVersion(raw)
    }
    var isPre = false
    if parts.count == 2 {
        let pre = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard !parts[1].isEmpty,
              !pre.contains(where: \.isEmpty),
              pre.allSatisfy({ $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) })
        else {
            throw ToolError.invalidVersion(raw)
        }
        isPre = true
    }
    return (text, isPre)
}

func parseBilingualNotes(from markdown: String) -> (zh: String, en: String) {
    let lines = markdown.components(separatedBy: .newlines)
    var englishParagraphs: [String] = []
    var chineseLines: [String] = []

    var skipChineseSection = false
    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("> **English**:") || trimmed.hasPrefix("> **English**：") {
            let cleaned = trimmed
                .replacingOccurrences(of: "> **English**:", with: "")
                .replacingOccurrences(of: "> **English**：", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty {
                englishParagraphs.append(cleaned)
            }
            continue
        }
        if trimmed.hasPrefix("## ") {
            let heading = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            if heading.hasPrefix("下载") || heading.hasPrefix("安装") || heading.hasPrefix("已知限制") {
                skipChineseSection = true
            } else {
                skipChineseSection = false
                chineseLines.append(heading)
            }
            continue
        }
        if !skipChineseSection {
            chineseLines.append(line)
        }
    }

    let zh = chineseLines
        .joined(separator: "\n")
        .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let en = englishParagraphs
        .joined(separator: "\n\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)

    if zh.isEmpty && en.isEmpty {
        let fallback = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        return (fallback, fallback)
    }
    return (zh.isEmpty ? en : zh, en.isEmpty ? zh : en)
}

func iso8601UTCNow() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: Date())
}

func runKeygen(args: [String]) throws {
    let wantsJSON = args.contains("--json")
    let privateKey = Curve25519.Signing.PrivateKey()
    let privB64 = privateKey.rawRepresentation.base64EncodedString()
    let pubB64 = privateKey.publicKey.rawRepresentation.base64EncodedString()

    if wantsJSON {
        let payload = ["privateKey": privB64, "publicKey": pubB64]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        print(String(data: data, encoding: .utf8)!)
    } else {
        print("BILINE_UPDATE_PRIVATE_KEY=\(privB64)")
        print("BILINE_UPDATE_PUBLIC_KEY=\(pubB64)")
    }
}

func runManifest(args: [String]) throws {
    var versionArg: String?
    var zipArg: String?
    var notesFileArg: String?
    var notesZhArg: String?
    var notesEnArg: String?
    var baseURLArg: String?
    var repoArg = "YIFO98/Biline"
    var publishedAtArg: String?
    var existingManifestArg: String?
    var outputArg = "latest.json"
    var requireSignature = false

    var index = 0
    while index < args.count {
        let arg = args[index]
        func nextValue() throws -> String {
            guard index + 1 < args.count else { throw ToolError.missingArgument(arg) }
            index += 1
            return args[index]
        }
        switch arg {
        case "--version": versionArg = try nextValue()
        case "--zip": zipArg = try nextValue()
        case "--notes-file": notesFileArg = try nextValue()
        case "--notes-zh": notesZhArg = try nextValue()
        case "--notes-en": notesEnArg = try nextValue()
        case "--base-url": baseURLArg = try nextValue()
        case "--repo": repoArg = try nextValue()
        case "--published-at": publishedAtArg = try nextValue()
        case "--existing-manifest": existingManifestArg = try nextValue()
        case "--output", "-o": outputArg = try nextValue()
        case "--require-signature": requireSignature = true
        default:
            throw ToolError.usage("Unknown option for manifest: \(arg)")
        }
        index += 1
    }

    guard let rawVersion = versionArg else { throw ToolError.missingArgument("--version") }
    guard let zipPath = zipArg else { throw ToolError.missingArgument("--zip") }

    let (normalizedVersion, isPrerelease) = try normalizeVersion(rawVersion)
    let zipURL = URL(fileURLWithPath: zipPath)
    guard let zipData = try? Data(contentsOf: zipURL), !zipData.isEmpty else {
        throw ToolError.invalidFile(zipPath)
    }

    let size = zipData.count
    let sha256 = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()

    var notesZh = ""
    var notesEn = ""
    if let notesFile = notesFileArg, !notesFile.isEmpty {
        guard let markdown = try? String(contentsOfFile: notesFile, encoding: .utf8) else {
            throw ToolError.invalidFile(notesFile)
        }
        let parsed = parseBilingualNotes(from: markdown)
        notesZh = parsed.zh
        notesEn = parsed.en
    }
    if let overrideZh = notesZhArg { notesZh = overrideZh }
    if let overrideEn = notesEnArg { notesEn = overrideEn }
    if notesZh.isEmpty && !notesEn.isEmpty { notesZh = notesEn }
    if notesEn.isEmpty && !notesZh.isEmpty { notesEn = notesZh }

    let zipFileName = zipURL.lastPathComponent
    var trimmedBase = (baseURLArg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmedBase.hasSuffix("/") { trimmedBase.removeLast() }
    let primaryZipURL: String? = trimmedBase.isEmpty ? nil : "\(trimmedBase)/\(zipFileName)"

    let cleanRepo = repoArg.trimmingCharacters(in: .whitespacesAndNewlines)
    let githubZipURL = cleanRepo.isEmpty
        ? nil
        : "https://github.com/\(cleanRepo)/releases/download/v\(normalizedVersion)/\(zipFileName)"

    let privKeyEnv = ProcessInfo.processInfo.environment["BILINE_UPDATE_PRIVATE_KEY"]?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var signatureB64: String?
    if !privKeyEnv.isEmpty {
        guard let keyData = Data(base64Encoded: privKeyEnv),
              let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
        else {
            throw ToolError.invalidPrivateKey
        }
        let payload = canonicalPayload(version: normalizedVersion, sha256: sha256, size: size)
        let sig = try privateKey.signature(for: Data(payload.utf8))
        signatureB64 = sig.base64EncodedString()
    } else if requireSignature {
        throw ToolError.missingArgument("BILINE_UPDATE_PRIVATE_KEY")
    } else {
        FileHandle.standardError.write(
            Data("warning: BILINE_UPDATE_PRIVATE_KEY is empty; writing unsigned manifest\n".utf8)
        )
    }

    let publishedAt = publishedAtArg ?? iso8601UTCNow()
    let entry = ReleaseEntry(
        version: normalizedVersion,
        publishedAt: publishedAt,
        notesZh: notesZh,
        notesEn: notesEn,
        primaryZipURL: primaryZipURL,
        githubZipURL: githubZipURL,
        size: size,
        sha256: sha256,
        ed25519: signatureB64
    )

    var previousStable: ReleaseEntry?
    var previousBeta: ReleaseEntry?
    if let existingPath = existingManifestArg,
       let existingData = try? Data(contentsOf: URL(fileURLWithPath: existingPath)),
       let existing = try? JSONDecoder().decode(PartialFeed.self, from: existingData) {
        previousStable = existing.stable
        previousBeta = existing.beta
    }

    let stableEntry = isPrerelease ? previousStable : entry
    let betaEntry = isPrerelease ? entry : previousBeta
    let primaryTop = stableEntry ?? entry

    let doc = ManifestDocument(
        version: primaryTop.version,
        publishedAt: primaryTop.publishedAt,
        notesZh: primaryTop.notesZh,
        notesEn: primaryTop.notesEn,
        primaryZipURL: primaryTop.primaryZipURL,
        githubZipURL: primaryTop.githubZipURL,
        size: primaryTop.size,
        sha256: primaryTop.sha256,
        ed25519: primaryTop.ed25519,
        stable: stableEntry,
        beta: betaEntry
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var jsonData = try encoder.encode(doc)
    jsonData.append(0x0A)
    try jsonData.write(to: URL(fileURLWithPath: outputArg), options: .atomic)
    FileHandle.standardError.write(
        Data("✓ Wrote \(outputArg) (version=\(normalizedVersion), size=\(size), signed=\(signatureB64 != nil))\n".utf8)
    )
}

func runVerify(args: [String]) throws {
    var manifestPath = "latest.json"
    var zipPath: String?
    var versionArg: String?
    var pubKeyArg = ProcessInfo.processInfo.environment["BILINE_UPDATE_PUBLIC_KEY"] ?? ""

    var index = 0
    while index < args.count {
        let arg = args[index]
        func nextValue() throws -> String {
            guard index + 1 < args.count else { throw ToolError.missingArgument(arg) }
            index += 1
            return args[index]
        }
        switch arg {
        case "--manifest": manifestPath = try nextValue()
        case "--zip": zipPath = try nextValue()
        case "--version": versionArg = try nextValue()
        case "--public-key": pubKeyArg = try nextValue()
        default:
            throw ToolError.usage("Unknown option for verify: \(arg)")
        }
        index += 1
    }

    guard let zipFile = zipPath else { throw ToolError.missingArgument("--zip") }
    guard let manifestData = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)) else {
        throw ToolError.invalidFile(manifestPath)
    }
    guard let zipData = try? Data(contentsOf: URL(fileURLWithPath: zipFile)) else {
        throw ToolError.invalidFile(zipFile)
    }

    let feed = try JSONDecoder().decode(PartialFeed.self, from: manifestData)
    let entry: ReleaseEntry
    if let wanted = versionArg {
        let version = try normalizeVersion(wanted).version
        let flat = try? JSONDecoder().decode(ReleaseEntry.self, from: manifestData)
        guard let match = [feed.stable, feed.beta, flat].compactMap({ $0 }).first(where: { $0.version == version }) else {
            throw ToolError.signatureFailed("no entry for version \(version) in \(manifestPath)")
        }
        entry = match
    } else if let s = feed.stable {
        entry = s
    } else if let b = feed.beta {
        entry = b
    } else {
        entry = try JSONDecoder().decode(ReleaseEntry.self, from: manifestData)
    }

    guard zipData.count == entry.size else {
        throw ToolError.signatureFailed("size mismatch (\(zipData.count) != \(entry.size))")
    }
    let actualSHA = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
    guard actualSHA == entry.sha256.lowercased() else {
        throw ToolError.signatureFailed("sha256 mismatch (\(actualSHA) != \(entry.sha256))")
    }

    let trimmedPub = pubKeyArg.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedPub.isEmpty {
        guard let pubData = Data(base64Encoded: trimmedPub),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else {
            throw ToolError.invalidPublicKey
        }
        guard let sigB64 = entry.ed25519, let sigData = Data(base64Encoded: sigB64) else {
            throw ToolError.signatureFailed("missing or invalid base64 ed25519 signature")
        }
        let payload = canonicalPayload(version: entry.version, sha256: entry.sha256, size: entry.size)
        guard pubKey.isValidSignature(sigData, for: Data(payload.utf8)) else {
            throw ToolError.signatureFailed("ed25519 signature verification failed")
        }
    }
    print("✓ Verified \(zipFile) against \(manifestPath) (version=\(entry.version))")
}

let usageText = """
Usage:
  swift scripts/update-tool.swift keygen [--json]
  swift scripts/update-tool.swift manifest --version <semver> --zip <path> [--notes-file <md>] [--base-url <url>] [--repo <owner/name>] [--output latest.json] [--require-signature]
  swift scripts/update-tool.swift verify --zip <path> [--manifest latest.json] [--version <semver>] [--public-key <base64>]
"""

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard let subcommand = arguments.first else {
        throw ToolError.usage(usageText)
    }
    let rest = Array(arguments.dropFirst())
    switch subcommand {
    case "keygen":
        try runKeygen(args: rest)
    case "manifest":
        try runManifest(args: rest)
    case "verify":
        try runVerify(args: rest)
    case "-h", "--help", "help":
        print(usageText)
    default:
        throw ToolError.usage("Unknown subcommand '\(subcommand)'.\n\(usageText)")
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
