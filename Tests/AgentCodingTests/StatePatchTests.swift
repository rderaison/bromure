import Foundation
import Testing
@testable import bromure_ac

struct StatePatchTests {
    typealias Object = [String: Any]
    @Test func roundTrips() throws {
        func json(_ value: Object) throws -> Data {
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        }
        var base: Object = ["rows": ["old": 1], "gone": 2, "epoch": "a", "generation": 0]
        for i in 0..<90 {
            let rows: [Object] = (0..<(i % 15)).map { ["id": $0, "text": $0 == i % 4 ? "✓ \(i)" : "same"] }
            let next: Object = ["rows": ["list": rows, "inner": [i, i+1]], "new": NSNull(),
                                "epoch": "a", "generation": i+1]
            let data = try #require(StatePatch.encode(previous: base, current: next, set: ["rows","new"],
                                                      unset: i == 0 ? ["gone"] : []))
            let patch = try #require(JSONSerialization.jsonObject(with: data) as? Object)
            let applied = try #require(StatePatch.apply(patch, to: base))
            #expect(try json(applied) == json(next))
            base = applied
        }
    }

    @Test func nestedJSONTypesSurvive() throws {
        let a: Object = ["tasks": [["values": [1, 0]]]]
        let b: Object = ["tasks": [["values": [true, false]]]]
        let diff = ACAutomationServer.changedSections(from: ACAutomationServer.comparableSections(a),
                                                       to: ACAutomationServer.comparableSections(b))
        #expect(diff.set == ["tasks"])
        let data = try #require(StatePatch.encode(previous: a, current: b, set: diff.set, unset: diff.unset))
        let packet = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        let updated = try #require(StatePatch.apply(packet, to: a))
        #expect(try JSONSerialization.data(withJSONObject: updated) == JSONSerialization.data(withJSONObject: b))
    }

    @Test func rejectBrokenBase() {
        let ops: [[Any]] = [[["x"], 2, 0, 1, []], [["x", -1] as [Any], 1], [["x"], 1, 0, Int.max, []],
                            [["x", true] as [Any], "bad"], [["missing"]], [[], 1]]
        for op in ops {
            #expect(StatePatch.apply(["v": 2, "ops": [op]], to: ["x": [1]]) == nil)
        }
        #expect(StatePatch.encode(previous: ["x":Array(repeating:1,count:300)],
                                  current: ["x":Array(repeating:2,count:300)], set:["x"], unset:[]) == nil)
    }
}
