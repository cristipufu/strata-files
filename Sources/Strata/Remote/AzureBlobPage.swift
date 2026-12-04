import CNativeReaders
import Foundation

/// Azure's list XML nests object properties under EnumerationResults/Blobs/Blob. Only that subtree is a file.
nonisolated final class AzureBlobPage: NSObject, XMLParserDelegate {
    struct Blob {
        let name: String
        let size: Int64
        let modified: Date?
        let prefix: Bool
        let version: String?
        let latest: Bool
    }

    private(set) var blobs: [Blob] = []
    private(set) var next: String?
    private var stack: [String] = []
    private var fields: [String: String] = [:]
    private var text = ""
    private var valid = true
    private var sawBlobs = false
    private let dates: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return format
    }()

    static func parse(_ data: Data) throws -> AzureBlobPage {
        guard data.count <= S3Client.maxBody, !declaresDocumentType(data) else { throw S3Error.badResponse }
        let page = AzureBlobPage()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = page
        guard (try? STXMLReader.parse(parser)) != nil, page.valid, page.sawBlobs else { throw S3Error.badResponse }
        return page
    }

    private func refuse(_ parser: XMLParser) { valid = false; parser.abortParsing() }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        guard stack.count < 24, !stack.isEmpty || name == "EnumerationResults" else { return refuse(parser) }
        stack.append(name)
        text = ""
        if stack == ["EnumerationResults", "Blobs"] { sawBlobs = true }
        if stack.count == 3 { fields = [:] }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count + string.utf8.count <= 16_384 else { return refuse(parser) }
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.popLast() == name else { return refuse(parser) }
        defer { text = "" }
        if stack == ["EnumerationResults"], name == "NextMarker" { next = text.isEmpty ? nil : text; return }
        guard stack.count >= 2, stack[1] == "Blobs" else { return }
        if (stack.count == 3 && ["Name", "VersionId", "IsCurrentVersion", "Deleted"].contains(name)) ||
           (stack.count == 4 && stack[3] == "Properties" && ["Content-Length", "Last-Modified"].contains(name)) {
            if fields.updateValue(text, forKey: name) != nil { refuse(parser) }
        } else if stack.count == 2, name == "Blob" || name == "BlobPrefix" {
            guard blobs.count < 5000, let key = fields["Name"], !key.isEmpty else { return refuse(parser) }
            if fields["Deleted"] == "true" { return }
            let prefix = name == "BlobPrefix"
            guard let size = prefix ? 0 : fields["Content-Length"].flatMap(Int64.init), size >= 0 else { return refuse(parser) }
            blobs.append(Blob(name: key, size: size, modified: fields["Last-Modified"].flatMap(dates.date(from:)),
                              prefix: prefix, version: fields["VersionId"], latest: fields["IsCurrentVersion"] == "true"))
        }
    }
}
