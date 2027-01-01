import Foundation

/// Why a choice of the person cannot be kept. It never has what they wrote.
public enum ChatConfigurationError: Error, Equatable, Sendable {
    case invalidName, privateData, invalidProgram, shellCommand, invalidArgument, invalidURL, invalidHeader, invalidVariable
    case duplicate, unknownAccount, unsupported, confirmationRequired, limitExceeded
}

/// An account of a CLI. The CLI signs in and keeps the credential. Nexo has nothing of it, not even whose it is.
public struct ChatAccount: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// The CLI as it already is on this Mac.
        case system
        /// With a folder of its own, which Nexo makes from the id and never reads.
        case isolated
    }

    /// A lowercase UUID: it names a folder. Chats keep it in `providerAccountId`.
    public let id: String
    public let provider: ChatProvider
    public let kind: Kind
    /// The one the person gave.
    public private(set) var name: String
    public var isEnabled: Bool
    /// The person agreed to have how much was used of this account read from what Claude Code says with its answers. The `statusLine`
    /// that they may have there stays as it is.
    public private(set) var allowsStatusLine: Bool
    /// A chat must choose again if settings recovery changed the binding, even if the folder kept its name.
    package private(set) var bindingID: UUID?

    public init(id: UUID = UUID(), provider: ChatProvider, kind: Kind, name: String) throws(ChatConfigurationError) {
        self.id = id.uuidString.lowercased()
        self.provider = provider
        self.kind = kind
        self.name = try Self.checked(name)
        isEnabled = true
        allowsStatusLine = false
        bindingID = nil
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: fields, debugDescription: "Invalid account ID")
        }
        provider = try fields.decode(ChatProvider.self, forKey: .provider)
        kind = try fields.decode(Kind.self, forKey: .kind)
        name = try Self.checked(fields.decode(String.self, forKey: .name))
        isEnabled = (try? fields.decode(Bool.self, forKey: .isEnabled)) ?? false
        allowsStatusLine = provider == .claudeCode && (try? fields.decode(Bool.self, forKey: .allowsStatusLine)) == true
        bindingID = try fields.decodeIfPresent(UUID.self, forKey: .bindingID)
    }

    package var usesSupportedProfile: Bool {
        provider == .antigravity ? kind == .system : kind == .isolated
    }

    package mutating func renewBinding() { bindingID = UUID() }

    public mutating func rename(_ name: String) throws(ChatConfigurationError) { self.name = try Self.checked(name) }

    public mutating func setStatusLine(allowed: Bool) throws(ChatConfigurationError) {
        guard provider == .claudeCode || !allowed else { throw .unsupported }
        allowsStatusLine = allowed
    }

    private static func checked(_ name: String) throws(ChatConfigurationError) -> String {
        guard ChatLimits.isPlain(name), name.contains(where: { !$0.isWhitespace }), name.utf8.count <= 100 else { throw .invalidName }
        guard !name.contains("://"), !PrivateText.hasEmail(name), !PrivateText.hasSecret(name),
              !PrivateText.hasSecretPair(name) else { throw .privateData }
        return name
    }
}

/// A model in one account. When the provider no longer has it, the favorite is unavailable, and never becomes another.
public struct ChatFavorite: Codable, Hashable, Sendable {
    public let accountId: String
    public let modelId: String

    public init(accountId: String, modelId: String) {
        self.accountId = accountId
        self.modelId = modelId
    }
}

/// What the person chose for every chat.
public struct ChatSettings: Equatable, Sendable {
    static let maximumAccounts = 64
    static let maximumFavorites = 500

    public private(set) var accounts: [ChatAccount] = []
    public private(set) var favorites: [ChatFavorite] = []
    /// For new chats.
    public private(set) var defaultPermissionMode = ChatPermissionMode.ask

    public init() {}

    public func account(_ id: String) -> ChatAccount? { accounts.first { $0.id == id } }

    public mutating func add(_ account: ChatAccount) throws(ChatConfigurationError) {
        guard accounts.count < Self.maximumAccounts else { throw .limitExceeded }
        guard self.account(account.id) == nil, account.kind != .system
                || !accounts.contains(where: { $0.kind == .system && $0.provider == account.provider }) else { throw .duplicate }
        accounts.append(account)
    }

    public mutating func update(_ account: ChatAccount) throws(ChatConfigurationError) {
        guard let index = accounts.firstIndex(where: {
            $0.id == account.id && $0.provider == account.provider && $0.kind == account.kind
        }) else { throw .unknownAccount }
        accounts[index] = account
    }

    /// Its folder stays: deleting it also takes the conversations of the CLI, and is another choice of the person.
    public mutating func removeAccount(_ id: String) {
        accounts.removeAll { $0.id == id }
        favorites.removeAll { $0.accountId == id }
    }

    public mutating func add(_ favorite: ChatFavorite) throws(ChatConfigurationError) {
        guard account(favorite.accountId) != nil else { throw .unknownAccount }
        guard ChatLimits.isName(favorite.modelId), !PrivateText.hasEmail(favorite.modelId), !PrivateText.hasSecret(favorite.modelId)
        else { throw .invalidName }
        guard !favorites.contains(favorite) else { return }
        guard favorites.count < Self.maximumFavorites else { throw .limitExceeded }
        favorites.append(favorite)
    }

    public mutating func remove(_ favorite: ChatFavorite) { favorites.removeAll { $0 == favorite } }

    package static func isSafeIdentifier(_ value: String) -> Bool {
        value.utf8.count <= 128 && value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.:@\/-]*/) != nil && isSafeLabel(value)
    }

    package static func isSafeLabel(_ value: String) -> Bool {
        ChatLimits.isName(value) && value.contains(where: { !$0.isWhitespace }) && !value.contains("://")
            && !PrivateText.hasEmail(value) && !PrivateText.hasSecret(value) && !PrivateText.hasSecretPair(value)
    }

    /// `confirmed` is an answer of the person to a question about full access, and to nothing else.
    public mutating func setDefaultPermissionMode(_ mode: ChatPermissionMode, confirmed: Bool = false) throws(ChatConfigurationError) {
        guard mode != .fullAccess || confirmed || defaultPermissionMode == .fullAccess else { throw .confirmationRequired }
        defaultPermissionMode = mode
    }

    /// For what comes from an older copy: the person may have taken back since then what it allows, or turned an account off.
    package mutating func removeGrants() {
        defaultPermissionMode = .ask
        for index in accounts.indices { accounts[index].removeGrants() }
    }

    package mutating func renewBindings() {
        for index in accounts.indices { accounts[index].renewBinding() }
    }
}

extension ChatAccount {
    fileprivate mutating func removeGrants() {
        isEnabled = false
        allowsStatusLine = false
    }
}
