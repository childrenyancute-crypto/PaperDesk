import Foundation

/// A private, reader-entered rating for one archived assistant answer.
public enum AnswerFeedbackRating: String, Codable, Sendable {
    case helpful
    case blocked
}

/// The latest manual rating and optional note for one assistant answer.
public struct AnswerFeedback: Equatable, Sendable {
    public let answerID: String
    public let rating: AnswerFeedbackRating
    public let comment: String
    public let updatedAt: Date

    public init(answerID: String, rating: AnswerFeedbackRating, comment: String, updatedAt: Date) {
        self.answerID = answerID
        self.rating = rating
        self.comment = comment
        self.updatedAt = updatedAt
    }
}
