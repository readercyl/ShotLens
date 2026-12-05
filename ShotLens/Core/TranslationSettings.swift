import Foundation
import Security

protocol TranslationSecretStore: AnyObject {
    func load() throws -> String?
    func save(_ value: String) throws
    func clear() throws
}

/// 让条目对任意调用方开放，避免每次重新构建（签名身份变化）后重新弹授权框。
enum SecretKeychainAccess {
    static let anyApplicationLabel = "ShotLens 翻译 API Key"

    /// trustedApplications 传 nil 表示信任所有应用，等价于 `security add-generic-password -A`。
    static func makeAnyApplicationAccess() -> SecAccess? {
        var access: SecAccess?
        guard SecAccessCreate(anyApplicationLabel as CFString, nil, &access) == errSecSuccess else { return nil }
        return access
    }
}

private final class KeychainTranslationSecretStore: TranslationSecretStore {
    private let isDevelopmentBuild = Bundle.main.bundleIdentifier == "com.qingcheng.shotlens.mac.development"
    private let releaseService = "com.qingcheng.shotlens.mac"
    private let service = Bundle.main.bundleIdentifier == "com.qingcheng.shotlens.mac.development" ? "com.qingcheng.shotlens.mac.development" : "com.qingcheng.shotlens.mac"
    private let account = "translation-api-key"
    private static let accessMigrationKey = "ShotLens_KeychainAllowsAnyApplication"
    private static let devKeySeededKey = "ShotLens_DevDidSeedKeyFromRelease"

    func load() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return seedFromReleaseKeychainIfNeeded()
        }
        guard status == errSecSuccess else { throw TranslationSecretStoreError.keychain(status) }
        guard let data = result as? Data else { return nil }
        widenAccessIfNeeded(storedData: data)
        return String(data: data, encoding: .utf8)
    }

    /// 开发版尚未保存独立 Key 时，只读读取一次正式版钥匙串条目并拷贝到开发版独立条目中，
    /// 绝不修改或删除正式版钥匙串条目。
    private func seedFromReleaseKeychainIfNeeded() -> String? {
        guard isDevelopmentBuild else { return nil }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.devKeySeededKey) else { return nil }

        let releaseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: releaseService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(releaseQuery as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        _ = try? addItem(with: data)
        defaults.set(true, forKey: Self.devKeySeededKey)
        return key
    }

    func save(_ value: String) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            try addItem(with: data)
            return
        }
        guard status == errSecSuccess else { throw TranslationSecretStoreError.keychain(status) }
    }

    func clear() throws {
        if isDevelopmentBuild {
            UserDefaults.standard.set(true, forKey: Self.devKeySeededKey)
            UserDefaults.standard.set(true, forKey: "ShotLens_DevDidSeedFromRelease")
        }
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TranslationSecretStoreError.keychain(status)
        }
    }

    private func addItem(with data: Data, account: String? = nil) throws {
        var item = baseQuery
        if let account {
            item[kSecAttrAccount as String] = account
        }
        item[kSecValueData as String] = data
        // 宽松 ACL 等价于信任任意进程，只允许开发版使用；正式版交给系统默认 ACL。
        if Bundle.main.bundleIdentifier == "com.qingcheng.shotlens.mac.development",
           let access = SecretKeychainAccess.makeAnyApplicationAccess() {
            item[kSecAttrAccess as String] = access
        } else {
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw TranslationSecretStoreError.keychain(status) }
    }

    /// 旧条目由历史构建创建，ACL 绑定在当时的签名上，重新编译就会重新索要授权。
    /// 第一次成功读取后就地把 ACL 放开；放不开时用宽松 ACL 重建一份，之后任何构建都不再询问。
    private func widenAccessIfNeeded(storedData: Data) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.accessMigrationKey) else { return }
        guard let item = currentItemReference() else { return }
        guard let permissiveAccess = SecretKeychainAccess.makeAnyApplicationAccess() else { return }

        if SecKeychainItemSetAccess(item, permissiveAccess) == errSecSuccess {
            defaults.set(true, forKey: Self.accessMigrationKey)
            return
        }

        // 重建失败会永久丢 Key：删除旧条目之前先确认新条目写得进去。
        // 钥匙串里的 add 无法与现存同 account 条目共存，因此这里只做一次试探性写入到暂存账号。
        let stagingAccount = account + "-migrating"
        var stagingQuery = baseQuery
        stagingQuery[kSecAttrAccount as String] = stagingAccount
        SecItemDelete(stagingQuery as CFDictionary)
        guard (try? addItem(with: storedData, account: stagingAccount)) != nil else { return }
        SecItemDelete(stagingQuery as CFDictionary)

        guard SecItemDelete(baseQuery as CFDictionary) == errSecSuccess else { return }
        guard (try? addItem(with: storedData)) != nil else {
            // 极端情况：删掉旧条目后写不回去，把数据落回暂存账号，避免彻底丢失
            _ = try? addItem(with: storedData, account: stagingAccount)
            return
        }
        defaults.set(true, forKey: Self.accessMigrationKey)
    }

    private func currentItemReference() -> SecKeychainItem? {
        var query = baseQuery
        query[kSecReturnRef as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let result else { return nil }
        return unsafeBitCast(result, to: SecKeychainItem.self)
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

private enum TranslationSecretStoreError: Error, ShotLensDiagnosticError {
    case keychain(OSStatus)

    var diagnosticCode: String { "settings.keychain_error" }

    var diagnosticMetadata: [String: String] {
        switch self {
        case .keychain(let status):
            return ["error_number": String(status)]
        }
    }
}

struct TranslationSettings: Equatable {
    /// 上一次读取钥匙串是否失败；失败时界面上的空 Key 不能当成用户删除。
    static var lastLoadFailed = false

    static let didChangeNotification = Notification.Name("ShotLensTranslationSettingsDidChange")
    static let apiEndpointKey = "ShotLens_LLM_APIEndpoint"
    static let apiKeyKey = "ShotLens_LLM_APIKey"
    static let modelKey = "ShotLens_LLM_Model"
    private static var secretStore: TranslationSecretStore = KeychainTranslationSecretStore()

    var apiEndpoint: String
    var apiKey: String
    var model: String

    var isLLMConfigured: Bool {
        !effectiveAPIEndpoint.isEmpty && !effectiveAPIKey.isEmpty
    }

    var effectiveAPIEndpoint: String {
        apiEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveAPIKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveModel: String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var chatCompletionsURL: URL? {
        let endpoint = normalizedEndpointString
        guard !endpoint.isEmpty else { return nil }

        if endpoint.caseInsensitiveHasSuffixPath("/chat/completions") {
            return URL(string: endpoint)
        }
        if endpoint.caseInsensitiveHasSuffixPath("/models") {
            return URL(string: endpoint.droppingPathSuffix("/models") + "/chat/completions")
        }
        return URL(string: endpoint + "/chat/completions")
    }

    var modelsURL: URL? {
        let endpoint = normalizedEndpointString
        guard !endpoint.isEmpty else { return nil }

        if endpoint.caseInsensitiveHasSuffixPath("/models") {
            return URL(string: endpoint)
        }
        if endpoint.caseInsensitiveHasSuffixPath("/chat/completions") {
            return URL(string: endpoint.droppingPathSuffix("/chat/completions") + "/models")
        }
        return URL(string: endpoint + "/models")
    }

    var apiAvailabilityText: String {
        guard isLLMConfigured else { return "未配置" }
        return "使用自定义 API"
    }

    var translationAvailabilitySummary: String {
        apiAvailabilityText
    }

    static func load() -> TranslationSettings {
        let defaults = UserDefaults.standard
        let apiKey = loadAPIKey(defaults: defaults)
        return TranslationSettings(
            apiEndpoint: defaults.string(forKey: apiEndpointKey) ?? "",
            apiKey: apiKey,
            model: defaults.string(forKey: modelKey) ?? ""
        )
    }

    @discardableResult
    func save() -> Bool {
        let defaults = UserDefaults.standard
        do {
            let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                // 钥匙串读取失败时界面上的空 Key 不是用户意图，不能当成删除
                guard !Self.lastLoadFailed else { return false }
                try Self.secretStore.clear()
            } else {
                try Self.secretStore.save(key)
            }
        } catch {
            ShotLensLogger.event("api_key_save_failed", level: .error, stage: "settings", outcome: "failed", error: error)
            return false
        }
        defaults.set(apiEndpoint.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.apiEndpointKey)
        defaults.set(model.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.modelKey)
        defaults.removeObject(forKey: Self.apiKeyKey)
        defaults.synchronize()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        return true
    }

    @discardableResult
    static func resetSavedConfiguration() -> Bool {
        do {
            try secretStore.clear()
        } catch {
            ShotLensLogger.event("api_key_clear_failed", level: .error, stage: "settings", outcome: "failed", error: error)
            return false
        }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: apiEndpointKey)
        defaults.removeObject(forKey: apiKeyKey)
        defaults.removeObject(forKey: modelKey)
        defaults.synchronize()
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        return true
    }

    @discardableResult
    static func clearSavedConfiguration() -> Bool {
        do {
            try secretStore.clear()
        } catch {
            ShotLensLogger.event("api_key_clear_failed", level: .error, stage: "settings", outcome: "failed", error: error)
            return false
        }
        let defaults = UserDefaults.standard
        defaults.set("", forKey: apiEndpointKey)
        defaults.removeObject(forKey: apiKeyKey)
        defaults.set("", forKey: modelKey)
        defaults.synchronize()
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
        return true
    }

    private var normalizedEndpointString: String {
        effectiveAPIEndpoint
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func loadAPIKey(defaults: UserDefaults) -> String {
        do {
            if let key = try secretStore.load(), !key.isEmpty {
                TranslationSettings.lastLoadFailed = false
                defaults.removeObject(forKey: apiKeyKey)
                return key
            }
            TranslationSettings.lastLoadFailed = false
        } catch {
            Self.lastLoadFailed = true
            ShotLensLogger.event("api_key_load_failed", level: .error, stage: "settings", outcome: "failed", error: error)
        }

        let legacyKey = defaults.string(forKey: apiKeyKey) ?? ""
        guard !legacyKey.isEmpty else { return "" }
        do {
            try secretStore.save(legacyKey)
            defaults.removeObject(forKey: apiKeyKey)
        } catch {
            ShotLensLogger.event("api_key_migration_failed", level: .error, stage: "settings", outcome: "failed", error: error)
        }
        return legacyKey
    }

    static func installSecretStoreForTesting(_ store: TranslationSecretStore) {
        secretStore = store
    }

}

private extension String {
    func caseInsensitiveHasSuffixPath(_ suffix: String) -> Bool {
        lowercased().hasSuffix(suffix.lowercased())
    }

    func droppingPathSuffix(_ suffix: String) -> String {
        guard caseInsensitiveHasSuffixPath(suffix) else { return self }
        return String(dropLast(suffix.count))
    }
}
