import Foundation
import GRDB
import C5hCore

/// SQL building blocks for the `account_key` column (see `AccountScope`).
enum AccountKeySQL {
    /// The provider's current account: the key of its latest tagged snapshot,
    /// or NULL when none is tagged. Served by the partial index
    /// `idx_usage_snapshots_account`, so it stays a point lookup even for a
    /// provider whose snapshots are never tagged (Codex).
    static let currentAccountSelect = """
        SELECT account_key FROM usage_snapshots
        WHERE provider_id = ? AND account_key IS NOT NULL
        ORDER BY captured_at DESC LIMIT 1
        """

    static let currentAccountSubquery = "(\(currentAccountSelect))"

    /// Row predicate equivalent to `AccountScope.includes` for the provider's
    /// current account: untagged rows always match, and with no current
    /// account (COALESCE falls back to the row's own key) every row matches.
    /// Takes the provider ID as its single argument.
    static let visibleToCurrentAccount =
        "(account_key IS NULL OR account_key = COALESCE(\(currentAccountSubquery), account_key))"
}

extension QueryInterfaceRequest {
    /// A tagged poll prefers its own row and may adopt a legacy row.
    /// An untagged poll can update only untagged rows. Keep a tagged match
    /// last so the caller can skip the write instead of inserting a duplicate
    /// visible to every account when identity lookup fails.
    func candidatesForUpsert(accountKey: String?) -> Self {
        guard let accountKey else {
            return order(sql: "account_key IS NOT NULL, start_at DESC")
        }
        return filter(Column("account_key") == accountKey || Column("account_key") == nil)
            .order(sql: "account_key IS NULL, start_at DESC")
    }
}
