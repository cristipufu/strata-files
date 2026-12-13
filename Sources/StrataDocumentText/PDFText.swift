import Foundation

package enum PDFTextError: Error { case malformed, limit }

package struct PDFTextRequest: Codable, Sendable {
    package static let byteLimit = 80 << 20
    package static let characterLimit = 120_000
    package static let pageLimit = 30
    package static let ocrPageLimit = 3
    package static let requestLimit = 256

    package let byteCount: Int
    package let characters: Int
    package let pages: Int
    package let ocrPages: Int

    package init(byteCount: Int, characters: Int, pages: Int, ocrPages: Int) throws {
        self.byteCount = byteCount
        self.characters = min(characters, Self.characterLimit)
        self.pages = min(pages, Self.pageLimit)
        self.ocrPages = min(ocrPages, Self.ocrPageLimit, self.pages)
        try validate()
    }

    package init(encoded: Data) throws {
        guard encoded.count <= Self.requestLimit else { throw PDFTextError.limit }
        self = try JSONDecoder().decode(Self.self, from: encoded)
        try validate()
    }

    private func validate() throws {
        guard (1...Self.byteLimit).contains(byteCount) else { throw PDFTextError.limit }
        guard (1...Self.characterLimit).contains(characters), (1...Self.pageLimit).contains(pages),
              (0...min(Self.ocrPageLimit, pages)).contains(ocrPages) else { throw PDFTextError.malformed }
    }
}

package struct PDFText: Codable, Sendable {
    // Even if every UTF-16 unit needs a six-byte JSON escape, the text and bounded metadata fit.
    package static let outputLimit = 1 << 20
    private static let titleByteLimit = 4096

    package let text: String
    package let title: String?
    package let pageCount: Int
    package let pageStarts: [Int]
    package let truncated: Bool
    package let usedOCR: Bool

    package init(text: String, title: String?, pageCount: Int, pageStarts: [Int], truncated: Bool, usedOCR: Bool) {
        self.text = text
        self.title = title.flatMap { $0.utf8.count <= Self.titleByteLimit ? $0 : nil }
        self.pageCount = pageCount
        self.pageStarts = pageStarts
        self.truncated = truncated
        self.usedOCR = usedOCR
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let starts = try fields.nestedUnkeyedContainer(forKey: .pageStarts)
        guard let count = starts.count, (1...PDFTextRequest.pageLimit).contains(count) else {
            throw PDFTextError.malformed
        }
        pageStarts = try fields.decode([Int].self, forKey: .pageStarts)
        pageCount = try fields.decode(Int.self, forKey: .pageCount)
        truncated = try fields.decode(Bool.self, forKey: .truncated)
        usedOCR = try fields.decode(Bool.self, forKey: .usedOCR)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        text = try fields.decode(String.self, forKey: .text)
    }

    package init(encoded: Data, request: PDFTextRequest) throws {
        guard encoded.count <= Self.outputLimit else { throw PDFTextError.limit }
        self = try JSONDecoder().decode(Self.self, from: encoded)
        let length = text.utf16.count
        let limit = usedOCR ? request.ocrPages : request.pages
        guard length <= request.characters, (title?.utf8.count ?? 0) <= Self.titleByteLimit,
              pageCount > 0, pageStarts.first == 0, pageStarts.count <= min(limit, pageCount),
              truncated || pageStarts.count == pageCount,
              pageStarts.allSatisfy({ isTextBoundary($0, length: length) }),
              zip(pageStarts, pageStarts.dropFirst()).allSatisfy({ $0 < $1 }) else { throw PDFTextError.malformed }
    }

    private func isTextBoundary(_ offset: Int, length: Int) -> Bool {
        guard (0...length).contains(offset) else { return false }
        let position = text.utf16.index(text.utf16.startIndex, offsetBy: offset)
        return String.Index(position, within: text) != nil
    }
}
