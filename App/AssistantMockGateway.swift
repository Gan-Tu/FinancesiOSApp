import Foundation

/// Deterministic development transport. No URLSession, credentials or provider
/// client are used, even when a real API key exists elsewhere on the machine.
@MainActor
final class AssistantMockGateway: AssistantGatewayProtocol {
    func connect() async throws -> String {
        guard AIInferencePolicy.usesIsolatedSample else {
            throw AssistantFailure("inference_disabled", "Real inference is disabled in development. Launch the isolated sample app with --demo for mock AI.")
        }
        return "local-developer"
    }
    func options() async throws -> AssistantJSON {
        .object(["version": .number(1), "models": .array(AssistantSettings.models.map {
            .object(["id": .string($0.id), "label": .string($0.label), "efforts": .array($0.efforts.map(AssistantJSON.string))])
        })])
    }
    func step(items: [AssistantJSON], settings: AssistantSettings, receive: @escaping @MainActor (AssistantStepEvent) throws -> Void) async throws {
        // The app appends the current time and saved instructions to every step
        // as user messages. They are not what the user asked.
        let lastUser = items.lastIndex { item in
            guard item["type"].string == "message", item["role"].string == "user" else { return false }
            let text = item["text"].string ?? ""
            return !["Current iPhone local time:", "My saved receipt suggestion instructions"].contains(where: text.hasPrefix)
        }
        let request = lastUser.map { items[$0]["text"].string ?? "" } ?? ""
        let results = lastUser.map { Array(items.dropFirst($0 + 1)).filter { $0["type"].string == "tool_result" } } ?? []
        let response: String
        if request.contains("MOCK_TABLE_REPLY") {
            response = """
            | Category | Amount |
            |:---|---:|
            | Coffee | $5.50 |
            | Lunch | $12.00 |
            """
        } else if request.contains("MID_TURN_STEER_OK") {
            response = "MID_TURN_STEER_OK"
        } else if request.contains("MOCK_SLOW_REPLY") {
            try receive(AssistantStepEvent(type: "text_delta", text: "Mock reply in progress…"))
            try await Task.sleep(for: .seconds(30))
            response = "Mock reply finished."
        } else if request.localizedCaseInsensitiveContains("Checking") {
            if results.isEmpty {
                try receive(AssistantStepEvent(type: "step_completed", continuation: "mock-only", calls: [
                    AssistantToolCall(id: UUID().uuidString, name: "get_balances", arguments: "{\"journal\":\"Personal\",\"account\":\"Checking\"}")
                ]))
                return
            }
            let result = results.last?["output"].string ?? "{}"
            response = "Mock Checking balance response from the local tool:\n\(result)"
        } else {
            response = "Mock response. Real inference is disabled in this development build."
        }
        try Task.checkCancellation()
        try receive(AssistantStepEvent(type: "step_completed", text: response, continuation: "mock-only", calls: []))
    }
    func upload(url: URL, fileID: String) async throws -> AssistantJSON {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 15 * 1024 * 1024 else { throw AssistantFailure("attachment_limit", "Chat files must be at most 15 MiB.") }
        return .object(["id": .string(UUID().uuidString), "file_id": .string(fileID), "filename": .string(url.lastPathComponent), "size_bytes": .number(Double(size))])
    }
    func transcribe(url: URL) async throws -> String {
        _ = try await connect()
        guard !(try Data(contentsOf: url)).isEmpty else { throw AssistantFailure("empty_audio", "No mock audio.") }
        try await Task.sleep(for: .milliseconds(300))
        return "What is my Checking balance in Personal?"
    }
}
