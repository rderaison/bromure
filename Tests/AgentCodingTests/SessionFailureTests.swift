import Foundation
import Testing
@testable import bromure_ac

// The beautified view can't see the agent's terminal by default, so a failure
// (bad key / expired sub) or a blocking prompt (folder-trust, /login) leaves it
// hung or desynced. These pin the terminal sniff against REAL captured output —
// the Claude `401 API key is invalid` banner and the actual trust dialog — plus
// the other supported agents' auth wording.
@Suite("Beautified terminal-state detection")
struct SessionFailureTests {

    // Verbatim from `sub` (claude, no key): the exact banner the first cut MISSED
    // because it read "invalid api key" and Claude says "API key is invalid".
    private let claude401 = """


        ✻ 401 API key is invalid. · Retrying in 8s · attempt 10/10

        ──────────────────────────────────────────────────────────────
        ❯
        ──────────────────────────────────────────────────────────────
          ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt
        """

    @Test("Claude 401 retry banner (real capture) is an auth failure")
    func claudeAuth() {
        let f = SessionFailure.detect(inScreen: claude401)
        #expect(f?.kind == .auth)
        #expect(f?.detail.contains("API key is invalid") == true)
    }

    @Test("Every supported agent's auth wording is covered")
    func crossAgentAuth() {
        // Codex / OpenAI
        #expect(SessionFailure.detect(inScreen: "Incorrect API key provided: sk-***.")?.kind == .auth)
        #expect(SessionFailure.detect(inScreen: "stream error: unexpected status 401 Unauthorized")?.kind == .auth)
        // xAI / Grok
        #expect(SessionFailure.detect(inScreen: "Error: invalid api key for x.ai")?.kind == .auth)
        // Kimi / Moonshot
        #expect(SessionFailure.detect(inScreen: "Invalid Authentication (401)")?.kind == .auth)
        // omp (Anthropic provider) — same shape as Claude
        #expect(SessionFailure.detect(inScreen: "authentication_error: x-api-key header is invalid")?.kind == .auth)
        // subscription / login
        #expect(SessionFailure.detect(inScreen: "Your subscription has expired.")?.kind == .auth)
        #expect(SessionFailure.detect(inScreen: "Not logged in — please run /login")?.kind == .auth)
        // Kimi Code's startup warning when its credential slot is empty — the
        // beautified view stalled on "Thinking…" until this was recognized.
        #expect(SessionFailure.detect(inScreen:
            "Skipped refreshing managed:kimi-code: OAuth provider \"managed:kimi-code\" requires login before it can be used.")?.kind == .auth)
    }

    @Test("Kimi's one-shot 'folder is not trusted' warning is not a trust prompt — the error after it is the state")
    func kimiWarningIsNotATrustDialog() {
        // Real capture from a worktree run: the warning mentions "Trust this
        // folder" and the screen's only /path is the LOG file. The old code
        // showed a trust card pointing at kimi-code.log and told the user to
        // go answer it in Linux — there was nothing to answer.
        let screen = """
        [bromure-ac] starting kimi in worktree…
        kimi version 2.0.2
        Warning: this folder is not trusted; skipped 1 project-level MCP server: bromure-delegation (stdio: python3 /mnt/bromure-meta/bromure-delegation-mcp.py).
          Run `kimi` here and choose "Trust this folder" to enable them.

        error: failed to run prompt: No model configured. Run `kimi` and use /login to sign in, then retry; or set default_model in config.toml.
        See log: /home/ubuntu/.kimi-code/logs/kimi-code.log
        [bromure-ac] kimi exited with status 133
        ubuntu@defaultworkspace:~/hello-260922-0813$
        """
        #expect(TerminalPrompt.detect(inScreen: screen, agent: "kimi") == nil)
        let state = TerminalScan.classify(screen, agent: "kimi")
        guard case .failure(let f)? = state else { Issue.record("expected a failure, got \(String(describing: state))"); return }
        #expect(f.kind == .generic)
        // Bottom-up scan: the launcher's exit line is the latest state and wins
        // over the "No model configured" error above it — either is the right
        // headline; what matters is that neither reads as a trust dialog.
        let d = f.detail.lowercased()
        #expect(d.contains("exited with status") || d.contains("no model configured"))
    }

    @Test("Codex's trust dialog, however it's worded, is answered from its own options")
    func codexTrustDialogIsAnswerable() {
        let screen = """
          > You are running Codex in /Users/me/Devel/bromure

            Since this folder is version controlled, you may wish to allow Codex to work in this folder without asking for approval.

          › 1. Yes, allow Codex to work in this folder without asking for approval
            2. No, ask me to approve edits and commands

            Press enter to continue
        """
        let p = TerminalPrompt.detect(inScreen: screen, agent: "codex")
        #expect(p?.kind == .picker)
        #expect(p?.options.map(\.index) == [1, 2])
        #expect(p?.options.first?.label.hasPrefix("Yes, allow Codex") == true)
        #expect(p?.detail == "/Users/me/Devel/bromure")
        #expect(p?.selectedOption == 1)
        #expect(p?.keys(picking: 1) == ["Enter"])
        // The older "Do you trust the contents…" wording too.
        let older = """
          You are in /home/ubuntu/proj
          Do you trust the contents of this directory? Working with untrusted contents comes with higher risk of prompt injection.
          › 1. Yes, continue
            2. No, quit
          Press enter to continue
        """
        let q = TerminalPrompt.detect(inScreen: older, agent: "codex")
        #expect(q?.kind == .picker)
        #expect(q?.options.map(\.label) == ["Yes, continue", "No, quit"])
    }

    @Test("Kimi's real trust dialog is answered from its own options")
    func kimiTrustDialogIsAnswerable() throws {
        // Real capture (kimi 2.0.2) of the interactive dialog. Read from its
        // shape (cursor row + aligned rows), so the card offers Kimi's own
        // choices, not a guess at which key means "trust".
        let screen = """
          Trust this folder?
          ↑↓ navigate · Enter select · Esc exit
          /home/ubuntu/trustprobe
          Project-level MCP servers are disabled until you explicitly choose Trust.
           ❯ Trust this folder
             Enable project MCP servers. Remembered for this folder.
             Don't trust
             Exit Kimi Code. Asked again next launch.
        """
        let p = try #require(TerminalPrompt.detect(inScreen: screen, agent: "kimi"))
        #expect(p.kind == .picker)
        #expect(p.detail == "/home/ubuntu/trustprobe")
        #expect(p.options.map(\.label) == ["Trust this folder", "Don't trust"])
        #expect(p.keys(picking: 1) == ["Enter"])
    }

    @Test("Credit/usage banners are read as a quota failure")
    func quotaBanner() {
        #expect(SessionFailure.detect(inScreen: "Credit balance is too low.")?.kind == .quota)
        #expect(SessionFailure.detect(inScreen: "You've reached your usage limit for this session.")?.kind == .quota)
        #expect(SessionFailure.detect(inScreen: "429 Too Many Requests")?.kind == .quota)
        #expect(SessionFailure.detect(inScreen: "Error: rate_limit_error — try again later")?.kind == .quota)
        // An answer that merely talks about a rate limit is not a banner.
        #expect(SessionFailure.detect(inScreen:
            "4. Sets logging to high, which removes the 3-per-minute rate limit. That also fixes the block undercount.") == nil)
    }

    @Test("Healthy output that merely mentions 'error' is NOT a failure")
    func noFalsePositive() {
        let screen = """
        ⏺ I've updated the config and the tests pass.
          The new error-handling path covers the timeout case now.
        >
        """
        #expect(SessionFailure.detect(inScreen: screen) == nil)
        #expect(TerminalScan.classify(screen) == nil)
    }

    @Test("An old banner scrolled out of the terminal tail is not the current state")
    func onlyTailCounts() {
        let filler = (1...50).map { "line \($0): all good, working…" }.joined(separator: "\n")
        let screen = "401 API key is invalid\n" + filler
        #expect(SessionFailure.detect(inScreen: screen) == nil)
    }

    // Verbatim from a fresh `claude` launch: the folder-trust dialog.
    private let trustDialog = """
         Accessing workspace:
         /tmp/trustprobe
         Quick safety check: Is this a project you created or one you trust? (Like your own code, a
         well-known open source project, or work from your team). If not, review what's in this folder.
         Claude Code'll be able to read, edit, and execute files here.
         Security guide
         ❯ No, exit
           Yes, I trust this folder
         Enter to confirm · Esc to cancel
        """

    @Test("Claude trust dialog (real capture) is a trust prompt answerable inline")
    func trustPrompt() {
        let p = TerminalPrompt.detect(inScreen: trustDialog)
        #expect(p?.kind == .trust)
        #expect(p?.canAnswerTrust == true)                 // "Yes, I trust this folder" present
        #expect(p?.detail == "/tmp/trustprobe")            // folder pulled from the dialog
        // And the classifier prioritizes the prompt over anything else.
        #expect(TerminalScan.classify(trustDialog) == .prompt(p!))
    }

    // Verbatim from a fresh install's first turn (2.1.258): the fullscreen
    // renderer upsell — a modal the chat used to hide entirely.
    private let fullscreenUpsell = """
        ∗ Churned for 2s · done 10:42 AM
        ────────────────────────────────────────────────────────────
         Try the new fullscreen renderer?

         · Flicker-free output — fixes the flashing you see during long responses
         · Mouse support — click to move your cursor or expand results
         · Selected text auto-copies to your clipboard

         ❯ 1. Yes, try it
           2. Not now

         Enter to confirm · Esc to cancel
        """

    @Test("An unknown modal picker (real capture) becomes a generic picker prompt")
    func genericPicker() {
        let p = TerminalPrompt.detect(inScreen: fullscreenUpsell)
        #expect(p?.kind == .picker)
        #expect(p?.title == "Try the new fullscreen renderer?")
        #expect(p?.options.map(\.label) == ["Yes, try it", "Not now"])
        #expect(p?.selectedOption == 1)
        #expect(p?.keys(picking: 2) == ["Down", "Enter"])   // from the highlighted row
        #expect(p?.keys(picking: 1) == ["Enter"])
        #expect(TerminalScan.classify(fullscreenUpsell) == .prompt(p!))
    }

    @Test("AskUserQuestion pickers are not generic picker prompts; permission prompts are cards the user answers")
    func genericPickerExclusions() {
        // AskUserQuestion's own card answers these ("Enter to select" footer).
        let question = """
         Which database should the service use?
         ❯ 1. Postgres
           2. SQLite
         Enter to select · Esc to cancel
        """
        #expect(TerminalPrompt.detect(inScreen: question) == nil)
        // A tool-permission prompt: surfaced so the chat isn't stuck behind
        // it — the user picks, the card only relays.
        let permission = """
         Bash command: rm -rf build
         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for rm commands
           3. No
         Enter to confirm · Esc to cancel
        """
        let p = TerminalPrompt.detect(inScreen: permission)
        #expect(p?.kind == .picker)
        #expect(p?.title == "Do you want to proceed?")
        #expect(p?.detail == "Bash command: rm -rf build")
        #expect(p?.options.map(\.label) == ["Yes", "Yes, and don't ask again for rm commands", "No"])
        #expect(p?.selectedOption == 1)
    }

    @Test("a numbered list in the agent's reply is not a dialog, whatever wording is around it")
    func replyListIsNotADialog() {
        let screen = """
        ⏺ The picker used to hide "Do you want to proceed?" prompts; now they show.
          When you want to test it, the Mac that hosts the VMs needs:
          1. a Claude subscription login;
          2. defaults write io.bromure.agentic-coding claude.accountFeatures -bool true;
          3. a restart of Bromure and of a Claude workspace.
          Then check /status, a normal conversation, remote control and artifacts.

        ────────────────────────────────────────────────────────────
        ❯\u{00a0}
        ────────────────────────────────────────────────────────────
          ? for shortcuts
        """
        #expect(TerminalPrompt.detect(inScreen: screen, agent: "claude") == nil)
    }

    @Test("Codex's command approval becomes a card")
    func codexApproval() {
        let screen = """
          Would you like to run the following command?

          Reason: fetch the release notes

          $ curl -sL https://example.com/notes

        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for this command (a)
          3. No, and tell Codex what to do differently (esc)

          Press enter to confirm or esc to cancel
        """
        let p = TerminalPrompt.detect(inScreen: screen, agent: "codex")
        #expect(p?.kind == .picker)
        #expect(p?.title == "Would you like to run the following command?")
        #expect(p?.options.count == 3)
        #expect(p?.options.first?.label == "Yes, proceed (y)")
        #expect(p?.selectedOption == 1)
        #expect(p?.detail.contains("$ curl -sL https://example.com/notes") == true)
    }

    @Test("Codex starts on its own: no approvals, no sandbox of its own inside the VM")
    @MainActor
    func codexAutonomy() {
        let s = AgentSession(profileID: UUID(), tool: .codex, title: "t")
        #expect(AgentSessionEngine.roleFlags(for: s).contains("--dangerously-bypass-approvals-and-sandbox"))
        #expect(AgentSessionEngine.roleFlags(for: AgentSession(profileID: UUID(), tool: .claude, title: "t")).isEmpty)
    }

    @Test("auto mode paused by its classifier (boxed dialog) becomes a card")
    func autoModePause() {
        let pause = """
         ● Reading the workspace's credentials…
         ╭──────────────────────────────────────────────────────────────╮
         │ Auto mode classifier requires confirmation for this command. │
         │ 3 consecutive actions were blocked. Please review the        │
         │ transcript before continuing.                                │
         │                                                              │
         │ Latest blocked action: [Credential Exploration]              │
         │   cat ~/.bromure/api_key.env                                 │
         │                                                              │
         │ Do you want to proceed?                                      │
         │ ❯ 1. Yes                                                     │
         │   2. No, and tell Claude what to do differently (esc)        │
         ╰──────────────────────────────────────────────────────────────╯
        """
        let p = TerminalPrompt.detect(inScreen: pause)
        #expect(p?.kind == .picker)
        #expect(p?.title == "Do you want to proceed?")
        #expect(p?.options.map(\.label) == ["Yes", "No, and tell Claude what to do differently (esc)"])
        #expect(p?.detail.contains("Latest blocked action: [Credential Exploration]") == true)
        #expect(p?.keys(picking: 2) == ["Down", "Enter"])
    }

    // Verbatim `/login` method menu from a real `claude` run.
    private let loginMenu = """
           Login
           Claude Code can be used with your Claude subscription or billed based on API usage through your Console account.
           Select login method:
           ❯ 1. Claude account with subscription · Pro, Max, Team, or Enterprise
             2. Anthropic Console account · API usage billing
             3. 3rd-party platform · Amazon Bedrock, Microsoft Foundry, or Vertex AI
           Esc to cancel
        """

    @Test("/login method menu is parsed into selectable options")
    func loginMethods() {
        let p = TerminalPrompt.detect(inScreen: loginMenu)
        #expect(p?.kind == .login)
        #expect(p?.loginMethods.map(\.index) == [1, 2, 3])
        #expect(p?.loginMethods.first?.label == "Claude account with subscription")   // tagline dropped
        #expect(p?.loginMethods[1].label == "Anthropic Console account")
        #expect(p?.authURL == nil)
        #expect(TerminalScan.classify(loginMenu) == .prompt(p!))
    }

    // Verbatim authorize stage — the OAuth URL (tmux -J joins the wrap) + the
    // "Paste code here" prompt.
    private let loginAuthorize = """
           Login
           Browser didn't open? Use the url below to sign in (c to copy)
        https://claude.com/cai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key&code_challenge=DepSMeJQ&code_challenge_method=S256&state=bA6KkQ
           Hold Shift while selecting to use your terminal's native copy
           Paste code here if prompted >
           Esc to cancel
        """

    @Test("/login authorize stage exposes the OAuth URL and the code field")
    func loginAuthorizeStage() {
        let p = TerminalPrompt.detect(inScreen: loginAuthorize)
        #expect(p?.kind == .login)
        #expect(p?.loginMethods.isEmpty == true)
        #expect(p?.awaitingCode == true)
        // Picks the leading https:// (not the encoded redirect_uri) and keeps the
        // whole joined URL through to the trailing &state=… .
        #expect(p?.authURL?.hasPrefix("https://claude.com/cai/oauth/authorize?code=true") == true)
        #expect(p?.authURL?.hasSuffix("state=bA6KkQ") == true)
    }

    @Test("An auth banner can't be the state once the model answered the latest prompt")
    func authGateOnModelAnswer() {
        func item(_ k: TranscriptItem.Kind) -> TranscriptItem { TranscriptItem(id: 0, kind: k, timestamp: nil) }
        let prompt = item(.userText("grep the sign-in detector"))
        // Nothing after the prompt, or only Claude's logged API error: not answered.
        #expect(!SessionFailure.modelAnswered(since: [prompt]))
        #expect(!SessionFailure.modelAnswered(since: [prompt, item(.assistantText("API Error: 401 · Please run /login"))]))
        // A tool call (whose output mentions "not logged in") proves the model is signed in.
        #expect(SessionFailure.modelAnswered(since: [prompt, item(.toolUse(name: "Bash", summary: "grep", detail: "{}")),
                                                     item(.toolResult(tool: "Bash", content: "not logged in", isError: false))]))
        // An answer from an earlier turn doesn't count for the new prompt.
        #expect(!SessionFailure.modelAnswered(since: [item(.assistantText("Done.")), prompt]))
    }

    // MARK: The conversation shares the screen with the agent's own messages

    private static func item(_ k: TranscriptItem.Kind) -> TranscriptItem { TranscriptItem(id: 0, kind: k, timestamp: nil) }
    private static let rule = String(repeating: "─", count: 60)
    /// `said` above Claude's live input box.
    private static func chat(_ said: String) -> String {
        "\(said)\n\n\(rule)\n❯\u{00a0}\n\(rule)\n  ? for shortcuts"
    }

    @Test("Ordinary output that mentions an error is not a failure",
          arguments: ["make: *** [all] exited with status 2", "The command exited with status 1.",
                      "❯ why do I get rate limit exceeded?", "Sources/x.swift:849: \"overloaded_error\",",
                      "  849 + case .quota: \"too many requests\"", "// 401 unauthorized means the key is bad",
                      "I match the text \"rate limit exceeded\" on screen."])
    func mentionsAreNotFailures(_ line: String) {
        #expect(SessionFailure.detect(inScreen: line, agent: "claude") == nil)
    }

    @Test("Prose about an error never stands: while it streams, once it's in the transcript, or in a tool's output")
    func proseDoesNotStand() throws {
        let prompt = Self.item(.userText("explain the retry code"))
        let line = "● The API returns too many requests when the token expired."
        let f = try #require(SessionFailure.detect(inScreen: Self.chat(line), agent: "claude"))
        #expect(f.evidence == .wording)
        // Being written: on screen before the transcript has it.
        #expect(!f.stands(in: [prompt], busy: true, settled: true))
        #expect(!f.stands(in: [prompt], busy: false, settled: false))
        // Written.
        #expect(!f.stands(in: [prompt, Self.item(.assistantText("The API returns **too many requests** when the token expired."))],
                          busy: false, settled: true))
        // A running tool prints it (even as an error line).
        let running = Self.item(.toolUse(name: "Bash", summary: "make test", detail: "{}"))
        let e = try #require(SessionFailure.detect(inScreen: "Error: rate limit exceeded", agent: "claude"))
        #expect(e.evidence == .errorLine)
        #expect(!e.stands(in: [prompt, running], busy: true, settled: true))
        // It printed it, and the agent went on.
        #expect(!e.stands(in: [prompt, running, Self.item(.toolResult(tool: "Bash", content: "Error: rate limit exceeded", isError: true))],
                          busy: false, settled: true))
    }

    @Test("Real failures still stand")
    func realFailuresStand() throws {
        let prompt = Self.item(.userText("hello"))
        // A retry loop: busy, and nothing in the transcript yet.
        let retry = try #require(SessionFailure.detect(inScreen: claude401, agent: "claude"))
        #expect(retry.stands(in: [prompt], busy: true, settled: false))
        // …also in the middle of a turn.
        #expect(retry.stands(in: [prompt, Self.item(.assistantText("Looking."))], busy: true, settled: false))
        // A banner that stays on an idle screen.
        let out = try #require(SessionFailure.detect(inScreen: Self.chat("Credit balance is too low."), agent: "claude"))
        #expect(out.stands(in: [prompt], busy: false, settled: true))
        // An agent that died.
        let died = try #require(SessionFailure.detect(
            inScreen: "[bromure-ac] starting kimi…\nerror: no such model\n[bromure-ac] kimi exited with status 1", agent: "kimi"))
        #expect(died.kind == .generic && died.stands(in: [prompt], busy: false, settled: false))
    }

    @Test("A dialog quoted above Claude's live input box raises no card")
    func quotedDialogs() {
        for said in ["● Quick safety check: it asks about the folder", "● Select login method: is its title",
                     "● Paste code here if prompted"] {
            #expect(TerminalPrompt.detect(inScreen: Self.chat(said), agent: "claude") == nil, "\(said)")
        }
        #expect(TerminalPrompt.detect(inScreen: trustDialog, agent: "claude")?.kind == .trust)
        #expect(TerminalPrompt.detect(inScreen: loginMenu, agent: "claude")?.kind == .login)
    }
}
