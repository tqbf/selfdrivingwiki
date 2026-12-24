import WikiFSTypes

/// The bodies shown when reviewing a workspace conflict.
public struct WorkspaceConflictReview: Codable, Sendable {
    /// The page in conflict, or nil for the wiki index.
    public let pageID: PageID?
    public let base: String?
    public let main: String?
    public let proposed: String
    /// Pass this value back unchanged when saving a resolution.
    public let revision: String
}
