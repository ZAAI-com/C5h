import Foundation

public struct UsageSnapshot: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var providerID: ProviderID
    public var capturedAt: Date
    public var rawJSON: String
    public var normalizedJSON: String
    /// Opaque key of the provider account this came from (see
    /// `ProviderAccountIdentity.accountKey`). `nil` when unknown: legacy rows,
    /// providers without an identity source, or a probe whose account lookup
    /// failed. A probe that saw a login switch is not saved at all.
    public var accountKey: String?

    public init(
        id: UUID = UUID(),
        providerID: ProviderID,
        capturedAt: Date = .now,
        rawJSON: String,
        normalizedJSON: String,
        accountKey: String? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.capturedAt = capturedAt
        self.rawJSON = rawJSON
        self.normalizedJSON = normalizedJSON
        self.accountKey = accountKey
    }
}
