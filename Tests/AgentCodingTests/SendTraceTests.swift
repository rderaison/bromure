import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// "I'm often getting 'Couldn't send message' in the beautified view": a
/// failed send now leaves a line in the app's log saying which step failed
/// and why -- the guest's exit code and stderr, a timeout -- where every
/// cause used to read as the same "Not sent" with nothing logged.
@MainActor
@Suite("Send trace: why a message wasn't typed")
struct SendTraceTests {
    let target = PaneTarget.index(3)

    @Test("a type step that exited non-zero keeps its exit code and stderr; the text is never logged")
    func failedStepKeepsWhy() async {
        let secret = "please refactor the billing module"
        var t = target
        t.foreground = .agent
        let trace = SendTrace("codex chat into tab 3", target: t, chars: secret.count)
        let out = await PaneTypeGuard.runType(target: t, text: secret) { @Sendable cmd in
            await trace.step(cmd) {
                .failure(GuestExecError.commandFailed(exitCode: 1, stderr: "can't find pane: %3\n"))
            }
        }
        let outcome = ChatQueueStore.Outcome.of(out)
        #expect(outcome == .unreachable)
        let line = trace.summary(outcome, seconds: 1.25)
        #expect(line.hasPrefix("codex chat into tab 3 -> UNREACHABLE"), "\(line)")
        #expect(line.contains("after 1.2s") || line.contains("after 1.3s"), "\(line)")
        #expect(line.contains("\(secret.count) chars"))
        #expect(line.contains("type ") && line.contains("ERROR exit 1: can't find pane: %3"), "\(line)")
        #expect(!line.contains(secret))
        #expect(SendTrace.worthLogging(outcome, seconds: 1.25))
    }

    @Test("steps are named; a box probe's output (the screen) is never logged, only its size")
    func stepsNamed() {
        var t = target
        t.foreground = .agent
        #expect(SendTrace.kind(PaneTypeGuard.boxProbeCommand(t), target: t) == "box probe")
        #expect(SendTrace.kind(PaneTypeGuard.enterCommand(t), target: t) == "enter again")
        #expect(SendTrace.kind(PaneTypeGuard.typeCommand(target: t, text: "hi"), target: t) == "type")
        #expect(SendTrace.kind("rm -f /tmp/x", target: t) == "unstage")
        let screen = "› my private draft\n"
        let d = SendTrace.describe(kind: "box probe", result: .success(screen), seconds: 0.3)
        #expect(!d.contains("private") && d.contains("\(screen.utf8.count)B"), "\(d)")
        #expect(SendTrace.describe(kind: "type", result: .success("x\n" + PaneTypeGuard.unconfirmedMarker), seconds: 9)
            .contains("[UNCONFIRMED]"))
        #expect(SendTrace.describe(kind: "type", result: .success(""), seconds: 0.1).contains("[no marker]"))
        #expect(SendTrace.describe(kind: "type", result: .failure(NoAnswer()), seconds: 20).contains("ERROR no answer"))
    }

    @Test("logged when it didn't go in or was slow; a quick clean send stays quiet")
    func whenLogged() {
        #expect(!SendTrace.worthLogging(.typed, seconds: 2))
        #expect(SendTrace.worthLogging(.typed, seconds: SendTrace.slowSeconds))
        for o: ChatQueueStore.Outcome in [.failed, .unreachable, .unconfirmed, .dropped, .held, .refused(.agent)] {
            #expect(SendTrace.worthLogging(o, seconds: 0.5))
        }
        #expect(SendTrace.clip(String(repeating: "a", count: 400)).count == 301)
        #expect(!SendTrace.clip("a\nb").contains("\n"))
    }
}
