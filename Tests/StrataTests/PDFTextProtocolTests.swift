import Foundation
import StrataDocumentText
import Testing

struct PDFTextProtocolTests {
    @Test func nativeReadsHaveAbsoluteLimitsEvenWithLargerCallerBudgets() throws {
        let request = try PDFTextRequest(byteCount: PDFTextRequest.byteLimit, characters: .max, pages: .max, ocrPages: .max)
        #expect(request.byteCount == PDFTextRequest.byteLimit)
        #expect(request.characters == PDFTextRequest.characterLimit)
        #expect(request.pages == PDFTextRequest.pageLimit)
        #expect(request.ocrPages == PDFTextRequest.ocrPageLimit)
        let small = try PDFTextRequest(byteCount: 1, characters: 1, pages: 1, ocrPages: 3)
        let decoded = try PDFTextRequest(encoded: JSONEncoder().encode(small))
        #expect(decoded.characters == 1 && decoded.pages == 1 && decoded.ocrPages == 1)
        for (characters, pages, ocr) in [(0, 1, 0), (1, 0, 0), (1, 1, -1), (1, 1, 2), (1, 31, 0), (120_001, 1, 0)] {
            let input = try JSONEncoder().encode(["byteCount": 1, "characters": characters, "pages": pages, "ocrPages": ocr])
            #expect(throws: PDFTextError.malformed) { try PDFTextRequest(encoded: input) }
        }
        for size in [-1, 0, PDFTextRequest.byteLimit + 1, Int.max] {
            let input = try JSONEncoder().encode(["byteCount": size, "characters": 1, "pages": 1, "ocrPages": 0])
            #expect(throws: PDFTextError.limit) { try PDFTextRequest(encoded: input) }
        }
        #expect(throws: PDFTextError.limit) { try PDFTextRequest(encoded: Data(count: PDFTextRequest.requestLimit + 1)) }
    }

    @Test func onlyCompleteWorkerRepliesWithinTheRequestCanSupplyPageMarkers() throws {
        let request = try PDFTextRequest(byteCount: 1, characters: 6, pages: 2, ocrPages: 0)
        let title = String(repeating: "😀", count: 150)
        func reply(starts: [Int] = [0, 4], count: Int = 2, text: String = "😀\n\n中文", ocr: Bool = false) throws -> Data {
            try JSONEncoder().encode(PDFText(text: text, title: title, pageCount: count, pageStarts: starts,
                                             truncated: false, usedOCR: ocr))
        }
        let bytes = try reply()
        let result = try PDFText(encoded: bytes, request: request)
        #expect(result.title == title && result.text.utf16.count == 6 && result.pageStarts == [0, 4])
        for malformed in try [Data(), bytes.dropLast(), bytes + Data([1]), reply(starts: []), reply(starts: [1, 4]),
                              reply(starts: [0, 0]), reply(starts: [0, -1]), reply(starts: [0, 1]), reply(starts: [0, 7]),
                              reply(starts: [0, 2, 4], count: 3), reply(count: 0), reply(count: 1), reply(count: 3),
                              reply(text: "1234567"), reply(ocr: true)] {
            #expect(throws: (any Error).self) { try PDFText(encoded: malformed, request: request) }
        }
        #expect(throws: PDFTextError.limit) {
            try PDFText(encoded: Data(count: PDFText.outputLimit + 1), request: request)
        }
    }

    @Test func theLargestEscapedTextFitsButExcessMetadataCannotCrossTheBoundary() throws {
        let request = try PDFTextRequest(byteCount: 1, characters: .max, pages: .max, ocrPages: 0)
        let text = String(repeating: "\u{1}", count: request.characters)
        let title = String(repeating: "a", count: 4096)
        let starts = Array(0..<request.pages)
        let reply = PDFText(text: text, title: title, pageCount: request.pages, pageStarts: starts,
                            truncated: false, usedOCR: false)
        let data = try JSONEncoder().encode(reply)
        let decoded = try PDFText(encoded: data, request: request)
        #expect(decoded.text == text && decoded.title == title && decoded.pageStarts == starts)
        let oversized = PDFText(text: text, title: title + "a", pageCount: request.pages, pageStarts: starts,
                                truncated: false, usedOCR: false)
        #expect(oversized.title == nil)
        var fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["title"] = title + "a"
        let longTitle = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: PDFTextError.malformed) { try PDFText(encoded: longTitle, request: request) }
        fields["title"] = title
        fields["pageStarts"] = Array(0...request.pages)
        let extraPage = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: PDFTextError.malformed) { try PDFText(encoded: extraPage, request: request) }
    }
}
