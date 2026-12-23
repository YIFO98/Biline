import Foundation

/// The player receives the exact immutable bytes used to construct the request.
/// A grant is valid only for this offer, never for another provider or retry.
public struct IntroOffer: Identifiable, Sendable {
    public let id = UUID()
    public let audio: Data
    public let startMs: Int
    public let endMs: Int
    public let provider: TranslationProvider
    public let model: String
    public let endpointHost: String
    public let estimateUSD: Double
    public let cached: Bool
    public let enhanced: Bool
    public let glossaryTerms: Int
    public let includesTitle: Bool

    public init(audio: Data, startMs: Int, endMs: Int, provider: TranslationProvider, model: String,
                endpointHost: String, estimateUSD: Double, cached: Bool, enhanced: Bool,
                glossaryTerms: Int, includesTitle: Bool) {
        self.audio = audio
        self.startMs = startMs
        self.endMs = endMs
        self.provider = provider
        self.model = model
        self.endpointHost = endpointHost
        self.estimateUSD = cached ? 0 : estimateUSD
        self.cached = cached
        self.enhanced = enhanced
        self.glossaryTerms = glossaryTerms
        self.includesTitle = includesTitle
    }
}

public enum IntroDecision: Sendable, Equatable {
    case approve(UUID)
    case skip
}

public typealias IntroReviewer = @Sendable (IntroOffer) async -> IntroDecision

public enum IntroReviewError: LocalizedError {
    case skipped
    public var errorDescription: String? { "未确认片头补听，原字幕未更改。" }
}
