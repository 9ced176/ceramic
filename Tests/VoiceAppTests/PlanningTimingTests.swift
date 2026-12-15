import Foundation
import Testing
@testable import VoiceApp

@Suite struct PlanningTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOICE_TEST_PLANNER_SETUP"] == "1"))
    func singleUsePreparation() async throws {
        let client = Codex()
        for _ in 0..<3 {
            let start = Timebase.now
            let models = try await client.planning.work { try client.takePlanner($0).models! }
            let cold = Timebase.now - start
            client.preparePlanning()
            try await client.planning.work { try $0.check() }
            let next = Timebase.now
            let ready = try await client.planning.work { try client.takePlanner($0).models! }
            let warm = Timebase.now - next
            #expect(ready == models)
            print(String(format: "Planning setup cold %.3f s, prepared %.3f s", cold, warm))
        }
    }
}

extension PlanningTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOICE_TEST_PLANNER_TURNS"] == "1"))
    func syntheticPlanWithoutExecution() async throws {
        let client = Codex()
        let planner = Planner(codex: client)
        for prepared in [false, true] {
            if prepared {
                client.preparePlanning()
                try await client.planning.work { try $0.check() }
            }
            let start = Timebase.now
            let plan = try await planner.resolve("Open Safari, then zoom in.", context: .init())
            print(String(format: "Plan only, prepared %d, %.3f s", prepared ? 1 : 0, Timebase.now - start))
            #expect(plan == [.desktop(.open("Safari")), .desktop(.shortcut(.zoomIn))])
        }
    }
}
