import CryptoKit
import Foundation

/// A stable reference from one archived answer to a goal and, optionally, a
/// smaller task inside that goal. The link intentionally does not contain a
/// paper ID because one goal may span several papers.
public struct ReadingGoalLink: Codable, Equatable, Sendable {
    public var goalID: String
    public var taskID: String?

    public init(goalID: String, taskID: String? = nil) {
        self.goalID = goalID
        self.taskID = taskID
    }
}

/// A location in any paper that contributed to a goal. `messageID` points to
/// the archived assistant answer that records the explanation, while
/// `contextID` can point directly back into the PDF.
public struct ReadingGoalSource: Codable, Equatable, Sendable {
    public var paperID: String
    public var documentHash: String
    public var pageIndex: Int
    public var contextID: String?
    public var messageID: String?

    public init(paperID: String, documentHash: String, pageIndex: Int,
                contextID: String? = nil, messageID: String? = nil) {
        self.paperID = paperID
        self.documentHash = documentHash
        self.pageIndex = pageIndex
        self.contextID = contextID
        self.messageID = messageID
    }
}

/// A short, durable explanation attached to one exact location in the paper
/// that supports the main reading goal. Evidence anchors deliberately keep the
/// source separate from the goal's human-facing text so older records and
/// clients can continue using those text fields unchanged.
public struct ReadingGoalEvidence: Codable, Equatable, Sendable {
    public let summary: String
    public let source: ReadingGoalSource

    public init(summary: String, source: ReadingGoalSource) {
        self.summary = summary
        self.source = source
    }
}

/// The passage in another paper that led the reader to this goal.
public struct ReadingGoalReferenceOrigin: Codable, Equatable, Sendable {
    public let source: ReadingGoalSource
    public let paperTitle: String
    public let referenceID: String
    public let referenceLabel: String

    public init(source: ReadingGoalSource, paperTitle: String, referenceID: String, referenceLabel: String) {
        self.source = source
        self.paperTitle = paperTitle
        self.referenceID = referenceID
        self.referenceLabel = referenceLabel
    }
}

/// A lightweight suggestion an external assistant can attach to an answer.
/// The reader shows it as a candidate and leaves adoption to the user.
public struct ReadingGoalSuggestion: Codable, Equatable, Sendable {
    public var title: String
    public var evidence: String
    /// A short explanation of why this question matters to the current goal.
    /// Older archived messages omit this field and decode it as nil.
    public var rationale: String?

    public init(title: String, evidence: String, rationale: String? = nil) {
        self.title = title
        self.evidence = evidence
        self.rationale = rationale
    }
}

/// A source answer to attach while a goal and its task tree are written. The
/// task ID is optional for the legacy overall-goal attachment, and explicit
/// for bulk task creation.
public struct ReadingGoalAttachment: Codable, Equatable, Sendable {
    public var source: ReadingGoalSource
    public var taskID: String?

    public init(source: ReadingGoalSource, taskID: String? = nil) {
        self.source = source
        self.taskID = taskID
    }
}

/// Input used by the app when a planner accepts several task suggestions at
/// once. `existingTaskID` makes an upstream rephrasing an in-place update;
/// leaving it nil creates a new task. `archivedAnswerSource` is kept separate
/// from the task's source because a planner may be based on a generated plan
/// while the archived answer that justifies it is elsewhere in the thread.
public struct ReadingGoalTaskDraft: Equatable, Sendable {
    public var existingTaskID: String?
    public var title: String
    public var question: String
    public var relationship: String?
    public var prerequisiteTaskIDs: [String]
    public var completionCriteria: String?
    public var sourceLabel: String?
    public var source: ReadingGoalSource
    /// Exact paper locations that support this child task. `nil` means a
    /// revision did not provide new evidence; an empty array explicitly
    /// clears previously stored anchors.
    public var evidenceAnchors: [ReadingGoalEvidence]?
    public var archivedAnswerSource: ReadingGoalSource?

    public init(existingTaskID: String? = nil, title: String, question: String,
                relationship: String? = nil, completionCriteria: String? = nil,
                sourceLabel: String? = nil, source: ReadingGoalSource,
                evidenceAnchors: [ReadingGoalEvidence]? = nil,
                archivedAnswerSource: ReadingGoalSource? = nil,
                prerequisiteTaskIDs: [String] = []) {
        self.existingTaskID = existingTaskID
        self.title = title
        self.question = question
        self.relationship = relationship
        self.prerequisiteTaskIDs = prerequisiteTaskIDs
        self.completionCriteria = completionCriteria
        self.sourceLabel = sourceLabel
        self.source = source
        self.evidenceAnchors = evidenceAnchors
        self.archivedAnswerSource = archivedAnswerSource
    }
}

public struct ReadingGoalTask: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var parentTaskID: String?
    public var title: String
    public var question: String
    /// How this task relates to the parent task. This is intentionally free
    /// text: clients may use values such as "clarifies", "tests", or
    /// "extends" without requiring a new app release for every vocabulary.
    public var relationship: String?
    /// IDs of sibling or ancestor tasks that should be understood first.
    /// This is optional so old goal records continue to decode unchanged.
    public var prerequisiteTaskIDs: [String]
    /// The observable condition that lets the reader decide whether this
    /// task is complete.
    public var completionCriteria: String?
    /// A short human-facing label for the source that produced this task
    /// (for example, "Codex suggestion" or "my question"). The durable
    /// location remains in `source`.
    public var sourceLabel: String?
    /// Exact paper locations that support this child task. Older goal records
    /// omit this field and decode it as nil.
    public var evidenceAnchors: [ReadingGoalEvidence]?
    public var source: ReadingGoalSource
    public let createdAt: Date
    public var resolution: String?
    public var resolvedAt: Date?
    public var resolutionSource: ReadingGoalSource?

    public init(id: String = UUID().uuidString, parentTaskID: String? = nil,
                title: String, question: String, relationship: String? = nil,
                prerequisiteTaskIDs: [String] = [],
                completionCriteria: String? = nil, sourceLabel: String? = nil,
                source: ReadingGoalSource,
                createdAt: Date = Date(), resolution: String? = nil,
                resolvedAt: Date? = nil, resolutionSource: ReadingGoalSource? = nil,
                evidenceAnchors: [ReadingGoalEvidence]? = nil) {
        self.id = id
        self.parentTaskID = parentTaskID
        self.title = title
        self.question = question
        self.relationship = relationship
        self.prerequisiteTaskIDs = prerequisiteTaskIDs
        self.completionCriteria = completionCriteria
        self.sourceLabel = sourceLabel
        self.evidenceAnchors = evidenceAnchors
        self.source = source
        self.createdAt = createdAt
        self.resolution = resolution
        self.resolvedAt = resolvedAt
        self.resolutionSource = resolutionSource
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentTaskID, title, question, relationship, prerequisiteTaskIDs,
             completionCriteria, sourceLabel, evidenceAnchors, source, createdAt,
             resolution, resolvedAt, resolutionSource
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try values.decode(String.self, forKey: .id)
        self.parentTaskID = try values.decodeIfPresent(String.self, forKey: .parentTaskID)
        self.title = try values.decode(String.self, forKey: .title)
        self.question = try values.decode(String.self, forKey: .question)
        self.relationship = try values.decodeIfPresent(String.self, forKey: .relationship)
        self.prerequisiteTaskIDs = try values.decodeIfPresent([String].self, forKey: .prerequisiteTaskIDs) ?? []
        self.completionCriteria = try values.decodeIfPresent(String.self, forKey: .completionCriteria)
        self.sourceLabel = try values.decodeIfPresent(String.self, forKey: .sourceLabel)
        self.evidenceAnchors = try values.decodeIfPresent([ReadingGoalEvidence].self, forKey: .evidenceAnchors)
        self.source = try values.decode(ReadingGoalSource.self, forKey: .source)
        self.createdAt = try values.decode(Date.self, forKey: .createdAt)
        self.resolution = try values.decodeIfPresent(String.self, forKey: .resolution)
        self.resolvedAt = try values.decodeIfPresent(Date.self, forKey: .resolvedAt)
        self.resolutionSource = try values.decodeIfPresent(ReadingGoalSource.self, forKey: .resolutionSource)
    }
}

public struct ReadingGoalSession: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var source: ReadingGoalSource
    public let createdAt: Date
    /// The user's reason for starting this reading path, before it became a
    /// formal goal. It is kept separately from `title` so a concise final
    /// goal does not erase the original motivation.
    public var motivation: String?
    /// Optional explanation of the chosen scope. This may describe why the
    /// goal is bounded to a section, paper, or comparison.
    public var scopeExplanation: String?
    /// A short description of the parts of this paper that support the goal.
    /// It is kept separate from the title so clients can present a concise
    /// numbered outline before showing the supporting detail.
    public var documentEvidence: String?
    /// Short, location-specific evidence supporting this main goal. The field
    /// is optional so goal sessions written before evidence anchors existed
    /// decode unchanged.
    public var evidenceAnchors: [ReadingGoalEvidence]?
    public var referenceOrigin: ReadingGoalReferenceOrigin?
    /// The observable condition that lets the reader decide whether this
    /// root goal is complete.
    public var completionCriteria: String?
    public var currentTaskID: String?
    public var tasks: [ReadingGoalTask]
    public var finalRecord: String?
    public var completedAt: Date?
    public var finalSource: ReadingGoalSource?

    /// The final-task drafting flow preserves the original motivation on save.
    /// Older manually saved goals and independent tasks do not carry it.
    public var isDocumentBasedFinalTask: Bool {
        motivation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    public init(id: String = UUID().uuidString, title: String,
                source: ReadingGoalSource, createdAt: Date = Date(),
                motivation: String? = nil, scopeExplanation: String? = nil,
                documentEvidence: String? = nil, completionCriteria: String? = nil,
                currentTaskID: String? = nil, tasks: [ReadingGoalTask] = [],
                finalRecord: String? = nil, completedAt: Date? = nil,
                finalSource: ReadingGoalSource? = nil,
                evidenceAnchors: [ReadingGoalEvidence]? = nil,
                referenceOrigin: ReadingGoalReferenceOrigin? = nil) {
        self.id = id
        self.title = title
        self.source = source
        self.createdAt = createdAt
        self.motivation = motivation
        self.scopeExplanation = scopeExplanation
        self.documentEvidence = documentEvidence
        self.evidenceAnchors = evidenceAnchors
        self.referenceOrigin = referenceOrigin
        self.completionCriteria = completionCriteria
        self.currentTaskID = currentTaskID
        self.tasks = tasks
        self.finalRecord = finalRecord
        self.completedAt = completedAt
        self.finalSource = finalSource
    }
}

public extension ReadingGoalSession {
    /// Short, deterministic code for durable references in notes, prompts and
    /// archived discussions. Unlike the displayed number, it never moves when
    /// other goals are added or reordered.
    var stableCode: String { "G" + ReadingGoalCode.short(id) }

    func stableCode(for taskID: String) -> String {
        stableCode + "." + ReadingGoalCode.short(taskID)
    }

    /// Returns the stable, human-facing number for this goal or one of its
    /// tasks. Numbers are derived from the immutable creation order and the
    /// parent links, so editing a title or recording a resolution never moves
    /// an existing item.
    ///
    /// The document-grounded main goal reserves number 1 even while its draft
    /// is waiting for confirmation. Other roots in the same paper therefore
    /// start at 2. The caller may pass the complete library list. Goals from
    /// other papers are ignored when calculating this paper's numbering.
    func displayNumber(in sessions: [ReadingGoalSession], taskID: String? = nil) -> String? {
        guard let numbers = displayNumbers(in: sessions) else { return nil }
        guard let taskID else { return numbers.root }
        return numbers.children[taskID]
    }

    func displayNumbers(in sessions: [ReadingGoalSession]) -> (root: String, children: [String: String])? {
        let roots = sessions.filter { $0.source.paperID == source.paperID }.sorted { lhs, rhs in
            if lhs.isDocumentBasedFinalTask != rhs.isDocumentBasedFinalTask { return lhs.isDocumentBasedFinalTask }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
        guard let index = roots.firstIndex(where: { $0.id == id }) else { return nil }
        let root = String(index + (roots.first?.isDocumentBasedFinalTask == true ? 1 : 2))
        var siblings: [String: Int] = [:]
        var children: [String: String] = [:]
        // Storage appends children after their parents. A malformed legacy
        // entry with no earlier parent still gets a readable number.
        for task in tasks where children[task.id] == nil {
            let parent = task.parentTaskID.flatMap { children[$0] } ?? root
            siblings[parent, default: 0] += 1
            children[task.id] = "\(parent).\(siblings[parent, default: 0])"
        }
        return (root, children)
    }
}

/// Deterministic short codes for goals and sub-goals. The alphabet skips
/// characters that are easy to confuse when read aloud or copied by hand.
public enum ReadingGoalCode {
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

    public static func short(_ value: String, length: Int = 5) -> String {
        guard !value.isEmpty else { return "00000" }
        let digest = SHA256.hash(data: Data(value.utf8))
        var bits: UInt64 = 0
        for byte in digest.prefix(5) { bits = (bits << 8) | UInt64(byte) }
        var characters: [Character] = []
        characters.reserveCapacity(length)
        for _ in 0..<length {
            characters.append(alphabet[Int(bits & 31)])
            bits >>= 5
        }
        return String(characters)
    }
}
