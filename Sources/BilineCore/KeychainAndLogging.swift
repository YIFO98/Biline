import Foundation
import Security

// MARK: - Log Redactor & Pacific Time Formatter

public enum LogRedactor {
    private static let patterns: [NSRegularExpression] = {
        let raw = [
            #"\b(?:Bearer|Basic)\s+[^\s"',;]+"#,
            #"\b(?:x-goog-api-key|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|authorization|key)["']?\s*[:=]\s*["']?[^\s"',;}&]+"#,
            #"(?:file://)?/Users/[^/\s]+(?:/[^\r\n"']*)?"#,
            #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#,
            #"sk-[A-Za-z0-9_\-]{12,}"#,
            #"AIza[0-9A-Za-z_\-]{20,}"#,
            #"x-goog-api-key:\s*[A-Za-z0-9._\-]{12,}"#,
            #"key=[A-Za-z0-9._\-]{16,}"#,
        ]
        return raw.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    public static func redact(_ input: String) -> String {
        var out = input
        for regex in patterns {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "[REDACTED_SECRET]")
        }
        return out
    }
}

public enum PacificTime {
    private static let tz = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -28800)!

    public static func timestamp(_ date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.timeZone = tz
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss zzz"
        return fmt.string(from: date)
    }

    public static func shortTimestamp(_ date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.timeZone = tz
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "MM-dd HH:mm zzz"
        return fmt.string(from: date)
    }

    public static func fullTimestamp(_ date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.timeZone = tz
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return fmt.string(from: date)
    }

    public static func parseTimecodeMs(_ raw: String) -> Int? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            seconds = seconds * 60 + value
        }
        // Reserve space for interval arithmetic and reject overflow instead of trapping.
        guard seconds < Double(Int.max / 2) / 1_000 else { return nil }
        return Int((seconds * 1_000).rounded())
    }

    public static func formatTimecode(ms: Int) -> String {
        let clamped = max(0, ms)
        let hours = clamped / 3_600_000
        let mins = (clamped % 3_600_000) / 60_000
        let secs = (clamped % 60_000) / 1000
        let millis = clamped % 1000
        if millis % 10 != 0 {
            if hours > 0 {
                return String(format: "%02d:%02d:%02d.%03d", hours, mins, secs, millis)
            }
            return String(format: "%02d:%02d.%03d", mins, secs, millis)
        }
        let centis = millis / 10
        if hours > 0 {
            return String(format: "%02d:%02d:%02d.%02d", hours, mins, secs, centis)
        }
        return String(format: "%02d:%02d.%02d", mins, secs, centis)
    }
}

// MARK: - App Code Signing Inspector (Zero Personal Info Exposure)

public enum AppSigningKind: String, Sendable, Equatable {
    case developerID = "developer_id"
    case appleDevelopment = "apple_development"
    case localCertificate = "local_certificate"
    case adHoc = "ad_hoc"
    case unsigned = "unsigned"

    public var isStableForKeychain: Bool {
        switch self {
        case .developerID, .appleDevelopment, .localCertificate:
            return true
        case .adHoc, .unsigned:
            return false
        }
    }

    public var displayTitle: String {
        switch self {
        case .developerID: return "Developer ID 稳定签名"
        case .appleDevelopment: return "Apple Development 稳定签名"
        case .localCertificate: return "本地证书稳定签名"
        case .adHoc: return "临时签名（Ad-hoc）"
        case .unsigned: return "未签名"
        }
    }

    public var plainSummary: String {
        switch self {
        case .developerID, .appleDevelopment, .localCertificate:
            return "使用相同签名更新时通常可复用授权。旧条目仍可能需要由你在系统提示中确认。"
        case .adHoc, .unsigned:
            return "临时签名每次重编或更新都会改变指纹，导致 macOS 重新询问钥匙串密码；运行 scripts/sign-app.sh 可一键绑定本机签名"
        }
    }
}

public struct AppCodeSigningInfo: Sendable, Equatable {
    public var kind: AppSigningKind
    public var bundleIdentifier: String?
    public var hasHardenedRuntime: Bool

    public init(kind: AppSigningKind, bundleIdentifier: String?, hasHardenedRuntime: Bool) {
        self.kind = kind
        self.bundleIdentifier = bundleIdentifier
        self.hasHardenedRuntime = hasHardenedRuntime
    }

    public var isStableForKeychain: Bool { kind.isStableForKeychain }
}

public enum CodeSigningInspector {
    /// Inspects the running process's macOS code signature without exposing personal email or certificate CN.
    public static func inspectCurrentApp() -> AppCodeSigningInfo {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let selfCode = code else {
            return AppCodeSigningInfo(kind: .unsigned, bundleIdentifier: Bundle.main.bundleIdentifier, hasHardenedRuntime: false)
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return AppCodeSigningInfo(kind: .unsigned, bundleIdentifier: Bundle.main.bundleIdentifier, hasHardenedRuntime: false)
        }
        return inspect(staticCode: sCode)
    }

    public static func inspectApp(at url: URL) -> AppCodeSigningInfo {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return AppCodeSigningInfo(kind: .unsigned, bundleIdentifier: nil, hasHardenedRuntime: false)
        }
        return inspect(staticCode: sCode)
    }

    private static func inspect(staticCode: SecStaticCode) -> AppCodeSigningInfo {
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any] else {
            return AppCodeSigningInfo(kind: .unsigned, bundleIdentifier: nil, hasHardenedRuntime: false)
        }

        let identifier = info[kSecCodeInfoIdentifier as String] as? String
        let rawFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdhoc = (rawFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let hasRuntime = (rawFlags & SecCodeSignatureFlags.runtime.rawValue) != 0
        let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []

        if isAdhoc || certs.isEmpty {
            return AppCodeSigningInfo(kind: .adHoc, bundleIdentifier: identifier, hasHardenedRuntime: hasRuntime)
        }

        let leafSummary = (SecCertificateCopySubjectSummary(certs[0]) as String? ?? "").lowercased()
        let kind = classifyCertificateSummary(leafSummary)
        return AppCodeSigningInfo(kind: kind, bundleIdentifier: identifier, hasHardenedRuntime: hasRuntime)
    }

    /// Pure classifier for unit tests (never stores or returns personal email / CN).
    public static func classifyCertificateSummary(_ summary: String) -> AppSigningKind {
        let lower = summary.lowercased()
        if lower.contains("developer id application") {
            return .developerID
        }
        if lower.contains("apple development") || lower.contains("mac developer") {
            return .appleDevelopment
        }
        if !lower.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .localCertificate
        }
        return .adHoc
    }
}

// MARK: - macOS Keychain API Key Storage (Zero Plaintext On Disk)

public protocol APIKeyStore: Sendable {
    func saveKey(_ value: String, for provider: TranslationProvider) throws
    func loadKey(for provider: TranslationProvider) -> String?
    func deleteKey(for provider: TranslationProvider) throws
    func hasKey(for provider: TranslationProvider) -> Bool
}

public final class KeychainAPIKeyStore: APIKeyStore, @unchecked Sendable {
    #if BILINE_OFFLINE_TESTS
    public static let shared = InMemoryAPIKeyStore()
    #else
    public static let shared = KeychainAPIKeyStore()
    #endif
    private let service: String
    private let cacheLock = NSLock()
    private let writeLock = NSLock()
    private var generation: [TranslationProvider: UInt64] = [:]
    private var sessionCache: [TranslationProvider: String] = [:]

    public init(service: String = "com.dyifoo.biline.apikeys") {
        self.service = service
    }

    private func account(for provider: TranslationProvider) -> String {
        "api_key_\(provider.rawValue)"
    }

    private func itemLabel(for provider: TranslationProvider) -> String {
        switch provider {
        case .openAI: return "Biline 字轨 · OpenAI API Key"
        case .gemini: return "Biline 字轨 · Gemini API Key"
        }
    }

    public func saveKey(_ value: String, for provider: TranslationProvider) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteKey(for: provider)
            return
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: provider),
        ]
        let changes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: itemLabel(for: provider),
        ]
        // Update existing credentials in place. A failed add must never discard the old value.
        let status = Self.updateOrInsert(update: {
            SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        }, insert: {
            var insert = query.merging(changes) { _, new in new }
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(insert as CFDictionary, nil)
        })
        guard status == errSecSuccess else {
            throw NSError(domain: "Biline.Keychain", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "钥匙串保存失败（错误码 \(status)）",
            ])
        }
        cacheLock.lock()
        generation[provider, default: 0] &+= 1
        sessionCache[provider] = trimmed
        cacheLock.unlock()
    }

    public func loadKey(for provider: TranslationProvider) -> String? {
        cacheLock.lock()
        if let cached = sessionCache[provider], !cached.isEmpty {
            cacheLock.unlock()
            return cached
        }
        let snapshot = generation[provider]
        cacheLock.unlock()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: provider),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }

        // Reading a key must never rewrite its ACL or undo a concurrent deletion.
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard snapshot == generation[provider] else { return sessionCache[provider] }
        sessionCache[provider] = value
        return value
    }

    public func deleteKey(for provider: TranslationProvider) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: provider),
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: "Biline.Keychain", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "钥匙串删除失败（错误码 \(status)）",
            ])
        }
        cacheLock.lock()
        generation[provider, default: 0] &+= 1
        sessionCache.removeValue(forKey: provider)
        cacheLock.unlock()
    }

    public func hasKey(for provider: TranslationProvider) -> Bool {
        cacheLock.lock()
        if let cached = sessionCache[provider], !cached.isEmpty {
            cacheLock.unlock()
            return true
        }
        cacheLock.unlock()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: provider),
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func updateOrInsert(update: () -> OSStatus, insert: () -> OSStatus) -> OSStatus {
        let status = update()
        guard status == errSecItemNotFound else { return status }
        let result = insert()
        return result == errSecDuplicateItem ? update() : result
    }
}

public final class InMemoryAPIKeyStore: APIKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TranslationProvider: String] = [:]

    public init(initial: [TranslationProvider: String] = [:]) {
        self.storage = initial
    }

    public func saveKey(_ value: String, for provider: TranslationProvider) throws {
        lock.lock(); defer { lock.unlock() }
        storage[provider] = value
    }

    public func loadKey(for provider: TranslationProvider) -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[provider]
    }

    public func deleteKey(for provider: TranslationProvider) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: provider)
    }

    public func hasKey(for provider: TranslationProvider) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !(storage[provider]?.isEmpty ?? true)
    }
}
