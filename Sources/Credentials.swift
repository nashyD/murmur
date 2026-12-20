import Foundation
import Security

/// What the cleanup call authenticates with.
enum APICredential: Equatable {
    /// A Console API key, sent as `x-api-key`.
    case apiKey(String)
    /// A short-lived token from the Anthropic CLI's browser sign-in.
    case bearer(String)
}

/// Finds a credential for the cleanup pass without the user having to keep a
/// secret in a text file.
///
/// Looked up in this order:
///   1. A key saved from the menu, held in the login Keychain.
///   2. `llmApiKey` in the config file, for people who already put one there.
///   3. `ANTHROPIC_API_KEY`, for launches from a shell.
///   4. The Anthropic CLI's sign-in (`ant auth login`), and only when
///      `llmUseCLISignIn` is switched on. Nothing to create or paste: the CLI
///      hands over a short-lived token on request. It is opt-in because that
///      sign-in was made for another tool, and using it without being asked
///      would send text off the machine on someone's behalf by surprise.
final class CredentialStore {
    static let shared = CredentialStore()

    enum Source: String {
        case keychain = "Keychain"
        case config = "config file"
        case environment = "environment"
        case cli = "ant sign-in"
    }

    private let lock = NSLock()
    private var keychainKey: String?
    private var keychainRead = false
    private var cliToken: String?
    private var cliTokenFetched = Date.distantPast
    private var cliKnownSignedIn = false

    /// How long a CLI token is reused before asking the CLI again. The CLI
    /// refreshes a token that is near expiry, so a short cache is all it takes
    /// to never hand the API a stale one.
    private static let cliTokenLifetime: TimeInterval = 240

    private static var service: String {
        Bundle.main.bundleIdentifier ?? "com.nashdavis.murmur"
    }
    private static let account = "anthropic-api-key"

    // MARK: - What the menu shows

    /// The source the next cleanup would use, from what is already known. Never
    /// blocks: the Keychain and the CLI are only consulted by `refresh`.
    func knownSource(config: Config) -> Source? {
        lock.lock()
        defer { lock.unlock() }
        if keychainKey != nil { return .keychain }
        if !config.llmApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .config
        }
        if !(ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? "").isEmpty {
            return .environment
        }
        return config.llmUseCLISignIn && cliKnownSignedIn ? .cli : nil
    }

    /// Whether the Anthropic CLI is on this Mac at all. A file check only: the
    /// CLI itself is not run, and its credentials are not touched, until the
    /// user switches the sign-in on.
    static var cliIsInstalled: Bool {
        cliCandidates.contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Reads the Keychain and asks the CLI whether it is signed in, off the
    /// main thread, then reports back on it.
    func refresh(config: Config, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async {
            self.loadKeychainKey(force: true)
            // Only when asked to, and only when nothing better is configured.
            if config.llmUseCLISignIn {
                let source = self.knownSource(config: config)
                if source == nil || source == .cli {
                    _ = self.cliAccessToken(force: true)
                }
            }
            DispatchQueue.main.async(execute: completion)
        }
    }

    // MARK: - What the call uses

    /// Resolves the credential. May launch the CLI, so never call it on the
    /// main thread.
    func credential(config: Config) -> (APICredential, Source)? {
        if let key = loadKeychainKey(force: false) { return (.apiKey(key), .keychain) }

        let fromConfig = config.llmApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromConfig.isEmpty { return (.apiKey(fromConfig), .config) }

        let fromEnvironment = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? ""
        if !fromEnvironment.isEmpty { return (.apiKey(fromEnvironment), .environment) }

        if config.llmUseCLISignIn, let token = cliAccessToken(force: false) {
            return (.bearer(token), .cli)
        }
        return nil
    }

    /// The API turned the credential down. Forget anything cached so the next
    /// dictation asks again instead of repeating the failure.
    func invalidateCLIToken() {
        lock.lock()
        cliToken = nil
        cliTokenFetched = .distantPast
        lock.unlock()
    }

    // MARK: - Keychain

    @discardableResult
    private func loadKeychainKey(force: Bool) -> String? {
        lock.lock()
        if keychainRead, !force {
            defer { lock.unlock() }
            return keychainKey
        }
        lock.unlock()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        var key: String?
        if status == errSecSuccess, let data = item as? Data {
            key = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if key?.isEmpty == true { key = nil }
        } else if status != errSecItemNotFound {
            Log.warn("keychain read failed (\(status)); cleanup will use another credential")
        }

        lock.lock()
        keychainKey = key
        keychainRead = true
        lock.unlock()
        return key
    }

    /// Saves a key from the menu. Replaces any key already stored.
    func saveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        deleteKey()

        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrLabel as String: "Murmur: Anthropic API key",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            Log.error("could not save the API key to the Keychain (\(status))")
            return false
        }
        lock.lock()
        keychainKey = trimmed
        keychainRead = true
        lock.unlock()
        Log.info("API key saved to the Keychain")
        return true
    }

    @discardableResult
    func deleteKey() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        lock.lock()
        keychainKey = nil
        keychainRead = true
        lock.unlock()
        return status == errSecSuccess || status == errSecItemNotFound
    }

    var hasKeychainKey: Bool {
        lock.lock()
        defer { lock.unlock() }
        return keychainKey != nil
    }

    // MARK: - Anthropic CLI

    /// launchd starts Murmur with a bare PATH, so the usual install locations
    /// are checked by hand.
    private static let cliCandidates = [
        "/opt/homebrew/bin/ant",
        "/usr/local/bin/ant",
        NSString(string: "~/go/bin/ant").expandingTildeInPath,
        NSString(string: "~/.local/bin/ant").expandingTildeInPath,
    ]

    private func cliAccessToken(force: Bool) -> String? {
        lock.lock()
        if !force, let cliToken,
           Date().timeIntervalSince(cliTokenFetched) < Self.cliTokenLifetime {
            lock.unlock()
            return cliToken
        }
        lock.unlock()

        guard let path = Self.cliCandidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else {
            lock.lock()
            cliKnownSignedIn = false
            lock.unlock()
            return nil
        }

        let token = Self.run(path, ["auth", "print-credentials", "--access-token"], timeout: 4)
        // A real token, and not Apache Ant answering about build.xml.
        let usable = token.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("sk-ant-") && !trimmed.contains(" ") ? trimmed : nil
        }

        lock.lock()
        cliToken = usable
        cliTokenFetched = usable == nil ? .distantPast : Date()
        cliKnownSignedIn = usable != nil
        lock.unlock()
        return usable
    }

    private static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice

        do { try process.run() } catch { return nil }

        let finished = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global(qos: .utility).async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
