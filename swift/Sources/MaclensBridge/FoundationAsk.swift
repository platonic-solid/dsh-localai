import Foundation
import FoundationModels
import Darwin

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

/// Write one JSON object followed by a newline to stdout and flush it
/// immediately. `print` is block-buffered when stdout is a pipe, so callers
/// that need NDJSON to arrive as generation proceeds must use this.
func emitStreamLine(_ value: [String: Any]) {
    fputs(jsonString(value) + "\n", stdout)
    fflush(stdout)
}

/// Streaming variant of `runAsk`: NDJSON on stdout, one line per snapshot.
///
/// The FoundationModels `ResponseStream` snapshot `content` is the text
/// generated *so far* (cumulative), not a delta. We therefore diff against
/// the previous snapshot and only print the new suffix.
///
/// Protocol:
///   {"event":"delta","text":"..."}
///   {"event":"done","task":"ask","text":"<full text>","seconds":<Double>}
/// On error the caller (main) prints {"error":"..."} and exits 1.
@available(macOS 27.0, *)
func runAskStream(prompt: String, instructions: String, imagePath: String) async throws {
    let model = SystemLanguageModel.default
    let session = LanguageModelSession(model: model)
    let text = instructions.isEmpty ? prompt : "\(instructions)\n\n\(prompt)"
    let t0 = Date()
    let stream: LanguageModelSession.ResponseStream<String>
    if !imagePath.isEmpty {
        let image = try loadCGImage(path: imagePath)
        stream = session.streamResponse(options: GenerationOptions(maximumResponseTokens: 800)) {
            Attachment(image)
            text
        }
    } else {
        stream = session.streamResponse(to: text)
    }

    var previous = ""
    for try await snapshot in stream {
        let content = snapshot.content
        let delta: String
        if content.hasPrefix(previous) {
            delta = String(content.dropFirst(previous.count))
        } else {
            // Defensive: if a snapshot ever stops extending the prefix, don't
            // silently drop or duplicate text — surface what is new.
            delta = content
        }
        if !delta.isEmpty {
            emitStreamLine(["event": "delta", "text": delta])
        }
        previous = content
    }
    emitStreamLine([
        "event": "done", "task": "ask", "text": previous,
        "seconds": Date().timeIntervalSince(t0),
    ])
}
