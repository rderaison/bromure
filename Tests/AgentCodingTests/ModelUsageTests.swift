import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// What a budget stands on: the tokens read off a model's reply, and their
/// list price.
@Suite("Model usage and prices")
struct ModelUsageTests {
    private func meter(_ text: String, pieces: Int = 7) -> ModelUsageMeter {
        var m = ModelUsageMeter()
        let d = Data(text.utf8)
        for i in stride(from: 0, to: d.count, by: pieces) { m.feed(d.subdata(in: i..<min(d.count, i + pieces))) }
        m.finish()
        return m
    }

    private let start = """
        event: message_start\r
        data: {"type":"message_start","message":{"model":"claude-opus-5-6","usage":{"input_tokens":10,"cache_creation_input_tokens":300,"cache_read_input_tokens":2000,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":200},"output_tokens":1}}}\r
        \r

        """

    @Test("Anthropic, streamed in small pieces: the last output count wins")
    func anthropicStream() {
        let m = meter(start + """
            data: {"type":"content_block_delta","delta":{"text":"my \\"usage\\" is {\\"output_tokens\\": 9999}"}}

            data: {"type":"message_delta","usage":{"output_tokens":50}}

            data: {"type":"message_stop"}
            """)
        #expect(m.model == "claude-opus-5-6")
        #expect(m.usage == ModelUsage(input: 10, output: 50, cacheRead: 2000, cacheWrite: 300, cacheWriteLong: 200))
    }

    @Test("a reply cut off midway still counts its prompt")
    func cutOff() {
        let m = meter(start + "data: {\"type\":\"content_block_del")
        #expect(m.usage.prompt == 2310)
        #expect(m.usage.output == 1)
    }

    @Test("Anthropic, in one piece")
    func anthropicWhole() {
        let m = meter("{\n \"model\": \"claude-sonnet-5-6\",\n \"usage\": {\"input_tokens\": 5,\n \"output_tokens\": 7}}")
        #expect(m.model == "claude-sonnet-5-6")
        #expect(m.usage == ModelUsage(input: 5, output: 7))
    }

    @Test("OpenAI counts cached tokens in its input; here each counts once")
    func openAI() {
        let r = meter("event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-6.2-sol\",\"usage\":{\"input_tokens\":1000,\"input_tokens_details\":{\"cached_tokens\":800},\"output_tokens\":40}}}\n\n")
        #expect(r.model == "gpt-6.2-sol")
        #expect(r.usage == ModelUsage(input: 200, output: 40, cacheRead: 800))
        let c = meter("data: {\"model\":\"gpt-5.4\",\"choices\":[],\"usage\":null}\n\ndata: {\"model\":\"gpt-5.4\",\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"prompt_tokens_details\":{\"cached_tokens\":4}}}\n\ndata: [DONE]\n\n")
        #expect(c.usage == ModelUsage(input: 6, output: 3, cacheRead: 4))
    }

    @Test("an error, a page or nothing at all counts nothing")
    func nothing() {
        for t in ["", "  \n", "<html>usage</html>", "{\"error\":{\"type\":\"overloaded\"}}", "data: {\"usage\":", "[1,2]"] {
            #expect(!meter(t).sawUsage, "\(t)")
        }
    }

    @Test("prices: the pages' own worked example, cache writes, and long prompts")
    func prices() throws {
        // Claude's pricing page: 10,000 + 40,000 cached + 15,000 out on Opus 5.6.
        let opus = try #require(ModelPrice.of("claude-opus-5-6"))
        #expect(abs(opus.cost(.init(input: 10_000, output: 15_000, cacheRead: 40_000)) - 0.348) < 1e-9)
        #expect(abs(opus.cost(.init(cacheWrite: 1_000_000, cacheWriteLong: 1_000_000)) - 8) < 1e-9)
        let haiku = try #require(ModelPrice.of("claude-haiku-5-5"))
        #expect(abs(haiku.cost(.init(input: 100_000)) - 0.01) < 1e-9)
        #expect(abs(haiku.cost(.init(input: 1, output: 1_000_000, cacheRead: 100_000)) - 2.5050005) < 1e-6)
        let sol = try #require(ModelPrice.of("gpt-6.2-sol"))
        #expect(abs(sol.cost(.init(input: 272_000)) - 0.544) < 1e-9)
        #expect(abs(sol.cost(.init(input: 272_001, output: 1_000_000)) - (1.088004 + 15)) < 1e-6)
    }

    @Test("a model is known by its dated, cloud and long-context names; an unknown one has no price")
    func names() {
        let opus = ModelPrice.of("claude-opus-5-6")
        #expect(opus != nil)
        for n in ["claude-opus-5-6[1m]", "claude-opus-5-6-20261101", "us.anthropic.claude-opus-5-6-20261101-v1:0",
                  "anthropic/claude-opus-5-6", "claude-opus-5-6@20261101"] {
            #expect(ModelPrice.of(n) == opus, "\(n)")
        }
        #expect(ModelPrice.of("gpt-5.5-2026-04-23") == ModelPrice.of("gpt-5.5"))
        for n in ["kimi-k3.1-pro", "claude-opus-9", "gpt-5.5-pro", "gpt-6.2-cyber", "claude-opus-5-60", ""] {
            #expect(ModelPrice.of(n) == nil, "\(n)")
        }
    }

    @Test("a spend adds up, says dollars with tokens, and never hides what has no price")
    func spend() {
        let a = ModelSpend(.init(input: 300_000, output: 2_000), model: "claude-opus-5-6")
        let b = ModelSpend(.init(input: 8_000), model: "kimi-k3.1-pro")
        #expect((a + b).text == "$1.24 (310k tokens)")
        #expect((a + b).unpricedTokens == 8_000)
        #expect(b.text == "8k tokens")
        #expect(ModelSpend.short(999_600) == "1.0M")
        #expect(ModelSpend.short(999_400) == "999k")
        #expect(ModelSpend.dollarText(0.004) == "<$0.01")
    }
}
