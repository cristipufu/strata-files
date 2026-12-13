import Foundation
import os
import StrataArchiveClient
import StrataArchives
import StrataDocumentText
import StrataModel
import StrataSupport

nonisolated extension TextExtractor {
    private static let pdfReads = WorkAllowance(limit: 2)
    private static let pdfTimeout: TimeInterval = 20
    private static let log = Logger(subsystem: "dev.strata.app", category: "pdf-text")

    // PDFKit can expand a whole page before returning even the first character. Never retry a failed worker in the app.
    @concurrent static func pdf(_ url: URL, options: Options, limits: ArchiveService.Limits = .init()) async -> ExtractedText? {
        guard options.maxCharacters > 0, options.maxPDFPages > 0, options.maxFileBytes > 0 else { return nil }
        return await pdfReads.run { () -> ExtractedText? in
            do {
                let source = try await localPDFSource(url)
                guard source.size > 0, source.size <= options.maxFileBytes else { return nil }
                let request = try PDFTextRequest(byteCount: Int(source.size), characters: options.maxCharacters,
                                                 pages: options.maxPDFPages, ocrPages: options.ocr ? options.maxOCRPages : 0)
                return try await readPDF(source, request: request, limits: limits)
            } catch is CancellationError {
                return nil
            } catch {
                log.debug("PDF text extraction failed with error \((error as NSError).code).")
                return nil
            }
        } ?? nil
    }

    private static func localPDFSource(_ url: URL) async throws -> FileReadSource {
        let result = await OwnThread.runUnlessCancelled {
            Result { try DatalessFile.withoutMaterializing { try FileReadSource(url) } }
        }
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    private static func readPDF(_ source: FileReadSource, request: PDFTextRequest,
                                limits: ArchiveService.Limits) async throws -> ExtractedText? {
        let input = ArchiveService.Secret(try JSONEncoder().encode(request))
        let (bytes, status) = try await source.read(allowingMaterialization: false) { file in
            try await ReadWorker.send(input, file: file, timeout: pdfTimeout, outputLimit: PDFText.outputLimit,
                                      worker: .pdf, limits: limits)
        }
        guard status == .success else {
            if status == .limit { log.notice("Skipped PDF text extraction at the worker resource limit.") }
            else { log.debug("PDF text extraction failed with status \(status.rawValue).") }
            return nil
        }
        let result = try PDFText(encoded: bytes, request: request)
        return ExtractedText(text: result.text, title: result.title, source: result.usedOCR ? .ocr : .pdf,
                             pageStarts: result.pageStarts, pageCount: result.pageCount, truncated: result.truncated)
    }
}
