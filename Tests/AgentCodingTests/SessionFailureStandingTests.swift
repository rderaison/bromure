import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// The failure a session stands on: the banner on its screen, weighed
/// against its conversation (the chat view's card on macOS, the server's scan
/// of the tab on Linux).
@Suite("A session's failure: the screen against the transcript")
struct SessionFailureStandingTests {
    static func item(_ id: Int, _ k: TranscriptItem.Kind) -> TranscriptItem { TranscriptItem(id: id, kind: k) }
    static let quota = SessionFailure(kind: .quota, detail: "You've hit your usage limit, resets at 5pm")
    static let auth = SessionFailure(kind: .auth, detail: "Please run /login to sign in again now")

    static func standing(_ f: SessionFailure?, prompt: Bool = false, _ items: [TranscriptItem]) -> SessionFailure? {
        SessionFailure.standing(onScreen: f, promptUp: prompt, recorded: SessionFailure.recorded(in: items), items: items)
    }

    @Test func aBannerStandsUnlessTheConversationSaysTheSameWords() {
        let ask = Self.item(1, .userText("go on"))
        #expect(Self.standing(Self.quota, [ask])?.kind == .quota)
        #expect(Self.standing(Self.quota, [])?.kind == .quota)
        let prose = Self.item(2, .assistantText("The card says: You've hit your `usage limit`, resets at 5pm."))
        #expect(Self.standing(Self.quota, [ask, prose]) == nil)
    }

    @Test func aModelThatAnsweredIsSignedIn() {
        let ask = Self.item(1, .userText("go on"))
        #expect(Self.standing(Self.auth, [ask])?.kind == .auth)
        #expect(Self.standing(Self.auth, [ask, Self.item(2, .assistantText("Done."))]) == nil)
    }

    @Test func aRecordedRefusalWinsUntilTheNextTurnAndABlockHasItsOwnRow() {
        let ask = Self.item(1, .userText("go on"))
        let refused = Self.item(2, .agentError(AgentAPIError(kind: .overloaded, status: 529, message: "Overloaded")))
        #expect(Self.standing(nil, [ask, refused])?.kind == .generic, "its banner scrolled away")
        #expect(Self.standing(nil, prompt: true, [ask, refused]) == nil, "a prompt is up")
        #expect(Self.standing(nil, [ask, refused, Self.item(3, .userText("again"))]) == nil)
        let block = Self.item(2, .agentError(AgentAPIError(kind: .other, status: 451, message: "blocked")))
        #expect(Self.standing(nil, [ask, block]) == nil)
        #expect(SessionFailure.endsOnBlock([ask, block]))
    }
}
