import Foundation

/// Contract ceilings only. Runtime owners must reserve capacity before doing work.
public enum ProjectLimits {
    public static let maximumRememberedGrants = 128
    public static let maximumBookmarkBytes = 64 * 1024
    public static let maximumDocumentBytes = 8 * 1024 * 1024
    public static let maximumGrantDisplayNameBytes = 4096
    public static let maximumFileIdentityBytes = 1024
    public static let maximumActiveEnumerationsPerWindow = 2
    public static let maximumActiveEnumerations = 4
    public static let maximumQueuedEnumerationsPerWindow = 8
    public static let maximumQueuedEnumerations = 32
    public static let maximumActiveRootScopes = 32
    public static let maximumCursorsPerWindow = 8
    public static let maximumCursors = 32
    public static let maximumFileDescriptors = 96
    public static let maximumPathDepth = 64
    public static let maximumNameBytes = 1024
    public static let maximumRelativePathBytes = 16 * 1024
    public static let maximumPageEntries = 256
    public static let maximumRawEntriesPerPage = 4096
    public static let pageWorkBudgetMilliseconds = 50
    public static let cancellationCheckStride = 64
    public static let maximumLoadedNodesPerWindow = 20_000
    public static let maximumLoadedNodes = 60_000
    public static let maximumRetainedPayloadBytes = 64 * 1024 * 1024
    /// Accepted S0 source-save retention envelope: immutable recovery plus the
    /// live submission/metadata allowance. This is one process-wide operation,
    /// never a queue or a general retained-payload pool.
    public static let maximumActiveSourceSaves = 1
    public static let maximumRetainedSourceSaveBytes = 3_571_712
}
