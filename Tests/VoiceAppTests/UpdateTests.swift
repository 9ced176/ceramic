import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite struct UpdateTests {
    @Test func restartWaitsForWork() {
        let model = MacModel(isolated: true)
        #expect(model.canRestartForUpdate)
        model.mode = .dictate
        #expect(!model.canRestartForUpdate)
        model.mode = .locked
        #expect(!model.canRestartForUpdate)
        model.mode = .assistant
        #expect(!model.canRestartForUpdate)
        model.mode = nil
        model.working = "Transcribing"
        #expect(!model.canRestartForUpdate)
        model.working = nil
        model.recovery = "unsaved"
        #expect(!model.canRestartForUpdate)
        model.recovery = nil
        model.feedback = .message("Draft ready")
        model.feedback?.copyableDraft = "Unsent"
        #expect(!model.canRestartForUpdate)
        model.hideResult()
        #expect(model.canRestartForUpdate)
        model.feedback = .ask("Another question?")
        #expect(!model.canRestartForUpdate)
        model.feedback = nil
        #expect(model.canRestartForUpdate)
    }
    @Test func channelAndSchedule() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = MacModel(isolated: true)
        let updates = Updates(model, defaults: defaults)
        #expect(!updates.beta && !updates.automatic && updates.daily)
        updates.automatic = true
        updates.beta = true
        #expect(Updates(model, defaults: defaults).beta && updates.automatic)
        updates.daily = false
        #expect(!updates.automatic)
    }
    @Test func modelIntegrity() throws {
        let data = Data("model".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let item = ModelFile(path: "ultra/a", size: 5, sha: ModelFile.digest(data), url: file)
        try data.write(to: file)
        #expect(try item.verify(file))
        try Data("other".utf8).write(to: file)
        #expect(try !item.verify(file))
    }
}
