import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class AgentTranscriptGeneratedMediaTests: XCTestCase {
    func testGeneratedImageProjectsAndSurvivesPersistenceAtEveryRetentionTier() throws {
        let media = AgentGeneratedMediaReference(kind: .image, fileURL: URL(fileURLWithPath: "/tmp/generated.png"))
        let image = AgentChatItem.assistantInline("", sequenceIndex: 1, generatedMedia: media)
        let answer = AgentChatItem.assistant("Here's the image.", sequenceIndex: 2)
        let source = AgentTranscriptIO.buildTranscript(
            from: [.user("Draw an image", sequenceIndex: 0), image, answer],
            terminalState: .completed,
            compact: false
        )

        for tier in AgentTranscriptRetentionTier.allCases {
            var transcript = source
            transcript.turns[0].retentionTier = tier
            let persisted = AgentTranscriptCompactor.compact(transcript)
            let data = try JSONEncoder().encode(persisted)
            let restored = try JSONDecoder().decode(AgentTranscript.self, from: data)
            let turn = try XCTUnwrap(restored.turns.first)
            XCTAssertEqual(turn.allActivities.first(where: { $0.id == image.id })?.generatedMedia, media, tier.rawValue)

            let projection = AgentTranscriptProjectionBuilder.build(from: restored)
            let rows = projection.workingRows + projection.archivedRows
            XCTAssertEqual(rows.compactMap(\.generatedMedia), [media], tier.rawValue)
            XCTAssertEqual(AgentTranscriptIO.terminalAssistantResponseText(in: turn), answer.text, tier.rawValue)
        }
    }

    func testCaptionlessImageProjectsAsAssistantContent() throws {
        let media = AgentGeneratedMediaReference(kind: .image, fileURL: URL(fileURLWithPath: "/tmp/image-only.png"))
        let image = AgentChatItem.assistantInline("", sequenceIndex: 1, generatedMedia: media)
        let transcript = AgentTranscriptIO.buildTranscript(
            from: [.user("Draw an image", sequenceIndex: 0), image],
            terminalState: .completed,
            compact: false
        )
        let turn = try XCTUnwrap(transcript.turns.last)

        XCTAssertEqual(AgentTranscriptProjectionBuilder.rows(for: turn, archived: false).compactMap(\.generatedMedia), [media])
        XCTAssertNil(AgentTranscriptIO.terminalAssistantResponseText(in: turn))
    }
}
