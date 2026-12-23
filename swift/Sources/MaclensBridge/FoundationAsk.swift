import Foundation
import FoundationModels

/// One-shot Apple Foundation Models call (macOS 27+), optionally grounded on
/// an image. This is the native replacement for shelling out to /usr/bin/fm:
/// the image is the same CGImage Vision just saw, with no temp-file round trip.
@available(macOS 27.0, *)
func runAsk(prompt: String, instructions: String, imagePath: String) async throws -> [String: Any] {
    let model = SystemLanguageModel.default
    let session = LanguageModelSession(model: model)
    let text = instructions.isEmpty ? prompt : "\(instructions)\n\n\(prompt)"
    let t0 = Date()
    if !imagePath.isEmpty {
        let image = try loadCGImage(path: imagePath)
        let response = try await session.respond(options: GenerationOptions(maximumResponseTokens: 800)) {
            Attachment(image)
            text
        }
        return ["task": "ask", "text": response.content, "seconds": Date().timeIntervalSince(t0)]
    }
    let response = try await session.respond(to: text)
    return ["task": "ask", "text": response.content, "seconds": Date().timeIntervalSince(t0)]
}
