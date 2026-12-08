import Foundation
import FusionCore

/// Placeholder bookkeeping for one accepted semantic completion. This value owns
/// no editor, storage, undo manager or service reference, performs no I/O, and
/// never mutates text: the retained session applies every selection and edit.
/// Ranges are absolute document UTF-16 offsets, matching the normalized
/// placeholders the insertion seam already validated. There is deliberately no
/// mirroring, no nesting and no placeholder synthesis here.
struct NativeEditorSnippetNavigation: Equatable {
    /// Matches the insertion seam's existing bound; navigation never tracks more.
    static let maximumPlaceholders = 32

    /// One already-admitted native text change, in UTF-16 units. The expected
    /// revision binds it to the exact pre-edit document this value describes.
    struct Edit: Equatable {
        let range: NSRange
        let replacementLength: Int
        let expectedRevision: UInt64
    }

    enum Step: Equatable {
        /// Select this placeholder and keep navigating.
        case select(NSRange)
        /// Move to the insertion end; navigation is over.
        case finish(NSRange)
    }

    let documentID: UUID
    let source: EditorSourceBinding?
    private(set) var revision: UInt64
    private(set) var placeholders: [NSRange]
    private(set) var insertionEnd: Int
    private(set) var index: Int

    var activeRange: NSRange { placeholders[index] }

    init?(documentID: UUID, source: EditorSourceBinding?, revision: UInt64,
          placeholders: [NSRange], insertionEnd: Int, textLength: Int) {
        guard !placeholders.isEmpty, placeholders.count <= Self.maximumPlaceholders else { return nil }
        self.documentID = documentID
        self.source = source
        self.revision = revision
        self.placeholders = placeholders
        self.insertionEnd = insertionEnd
        index = 0
        guard isConsistent(withTextLength: textLength) else { return nil }
    }

    /// Only the exact document, source binding and revision this value was last
    /// reconciled against may keep navigating.
    func matches(documentID: UUID, source: EditorSourceBinding?, revision: UInt64) -> Bool {
        self.documentID == documentID && self.source == source && self.revision == revision
    }

    /// Sorted, nonoverlapping, inside the inserted region and inside the text.
    func isConsistent(withTextLength textLength: Int) -> Bool {
        guard placeholders.indices.contains(index),
              placeholders.count <= Self.maximumPlaceholders,
              insertionEnd >= 0, insertionEnd <= textLength else { return false }
        var priorEnd = 0
        for placeholder in placeholders {
            guard placeholder.location != NSNotFound, placeholder.length >= 0,
                  placeholder.location >= priorEnd,
                  placeholder.length <= insertionEnd - placeholder.location else { return false }
            priorEnd = placeholder.location + placeholder.length
        }
        return true
    }

    /// Accepts only a change wholly inside the active placeholder. That
    /// placeholder absorbs the exact UTF-16 delta; later placeholders and the
    /// insertion end shift by it, and earlier placeholders never move. Any other
    /// change is refused so the caller can end navigation instead of guessing.
    mutating func applying(_ edit: Edit, revision newRevision: UInt64, textLength: Int) -> Bool {
        guard edit.expectedRevision == revision, newRevision != revision,
              edit.range.location != NSNotFound, edit.range.location >= 0,
              edit.range.length >= 0, edit.replacementLength >= 0 else { return false }
        let active = activeRange
        guard edit.range.location >= active.location,
              edit.range.length <= active.location + active.length - edit.range.location else { return false }
        let delta = edit.replacementLength - edit.range.length
        var updated = placeholders
        guard active.length + delta >= 0 else { return false }
        updated[index] = NSRange(location: active.location, length: active.length + delta)
        for later in updated.indices where later > index {
            guard updated[later].location + delta >= 0 else { return false }
            updated[later] = NSRange(location: updated[later].location + delta, length: updated[later].length)
        }
        var candidate = self
        candidate.placeholders = updated
        candidate.insertionEnd = insertionEnd + delta
        candidate.revision = newRevision
        guard candidate.isConsistent(withTextLength: textLength) else { return false }
        self = candidate
        return true
    }

    /// Forward past the last placeholder finishes at the insertion end. Backward
    /// from the first stays there, so Shift-Tab cannot fall out of the arguments.
    mutating func advance(reverse: Bool) -> Step {
        if reverse {
            index = max(0, index - 1)
            return .select(placeholders[index])
        }
        guard index + 1 < placeholders.count else {
            return .finish(NSRange(location: insertionEnd, length: 0))
        }
        index += 1
        return .select(placeholders[index])
    }
}
