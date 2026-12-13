import Foundation
import Vision

package enum ImageTextRecognition {
    package static func read(_ image: CGImage) async -> String? {
        await recognizedText { level in
            var request = RecognizeTextRequest()
            request.recognitionLevel = level
            let observations = try await request.perform(on: image)
            try Task.checkCancellation()
            return observations.compactMap { $0.topCandidates(1).first?.string }
        }
    }

    package nonisolated(nonsending) static func recognizedText(
        using recognize: (RecognizeTextRequest.RecognitionLevel) async throws -> [String]
    ) async -> String? {
        // The accurate model can fail on a Mac where Vision's CPU text recognizer still works.
        for level in [RecognizeTextRequest.RecognitionLevel.accurate, .fast] {
            guard !Task.isCancelled else { return nil }
            do {
                let lines = try await recognize(level)
                guard !Task.isCancelled else { return nil }
                if !lines.isEmpty { return lines.joined(separator: "\n") }
            } catch is CancellationError {
                return nil
            } catch { continue }
        }
        return nil
    }
}
