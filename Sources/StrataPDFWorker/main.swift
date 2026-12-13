import CArchiveSandbox
import CNativeReaders
import Foundation
import StrataDocumentText
import StrataSupport

// Vision retains its recognition model across pages. Keep the smaller allowance until a scan actually needs it.
private let limits = strata_framework_limits(cpu_microseconds: 10_000_000, resident_bytes: 384 << 20, ocr_bytes: 768 << 20)

private func overBudget() -> Bool { strata_read_over_cpu() != 0 || strata_read_over_memory() != 0 }

private func checkResources() throws {
    if overBudget() { throw PDFTextError.limit }
}

private func readFile(size: Int) throws -> Data {
    let file = FileHandle(fileDescriptor: 3, closeOnDealloc: false)
    return try DatalessFile.withoutMaterializing {
        try FileRead.localContents(file, size: size, checkCancellation: checkResources)
    }
}

private func recognize(_ document: STExtractedDocument, reader: STPDFReader, request: PDFTextRequest) async throws -> PDFText {
    guard strata_read_begin_ocr() != 0 else { throw PDFTextError.limit }
    var text = ""
    var starts: [Int] = []
    var truncated = document.truncated || document.scannedPageIndexes.count > request.ocrPages
    var remaining = request.characters
    pages: for page in document.scannedPageIndexes.prefix(request.ocrPages) {
        guard remaining > 0 else { truncated = true; break }
        try checkResources()
        let image = try autoreleasepool { try reader.image(forPage: page.uintValue).image }
        let recognized = await ImageTextRecognition.read(image) ?? ""
        starts.append(request.characters - remaining)
        for character in recognized + "\n\n" {
            let length = character.utf16.count
            guard length <= remaining else { truncated = true; break pages }
            text.append(character)
            remaining -= length
        }
    }
    return PDFText(text: text, title: document.title, pageCount: document.pageCount, pageStarts: starts,
                   truncated: truncated, usedOCR: true)
}

private func extract(_ request: PDFTextRequest) async throws -> PDFText {
    let reader = try STPDFReader.open(readFile(size: request.byteCount))
    try checkResources()
    let document = try reader.read(maxCharacters: UInt(request.characters), maxPages: UInt(request.pages),
                                   cancelled: overBudget)
    guard !document.pageStarts.isEmpty else { throw PDFTextError.malformed }
    if request.ocrPages > 0, document.scannedPageIndexes.count == document.pageStarts.count {
        return try await recognize(document, reader: reader, request: request)
    }
    return PDFText(text: document.text, title: document.title, pageCount: document.pageCount,
                   pageStarts: document.pageStarts.map(\.intValue), truncated: document.truncated, usedOCR: false)
}

private func run() async -> Int32 {
    let setup = strata_framework_worker_start(CommandLine.argc, CommandLine.unsafeArgv, limits)
    guard setup == 0 else { return setup }
    do {
        try checkResources()
        let input = try FileHandle.standardInput.read(upToCount: PDFTextRequest.requestLimit + 1) ?? Data()
        let request = try PDFTextRequest(encoded: input)
        let result = try await extract(request)
        let output = try JSONEncoder().encode(result)
        guard output.count <= PDFText.outputLimit else { throw PDFTextError.limit }
        try checkResources()
        try FileHandle.standardOutput.write(contentsOf: output)
        return 0
    } catch PDFTextError.limit, CocoaError.userCancelled {
        return Int32(strata_archive_limit)
    } catch {
        return Int32(strata_archive_unreadable)
    }
}

exit(await run())
