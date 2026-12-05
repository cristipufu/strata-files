import CNativeReaders
import Foundation

/// Parses only direct members of the service collection. Unknown XML subtrees cannot introduce a bucket.
nonisolated final class BucketListXML: NSObject, XMLParserDelegate {
    enum Format { case s3, azure }

    private let format: Format
    private let root: String
    private let collection: [String]
    private let entry: [String]
    private let tokenElement: String
    private var sawToken = false

    private init(_ format: Format) {
        self.format = format
        root = format == .s3 ? "ListAllMyBucketsResult" : "EnumerationResults"
        collection = [root, format == .s3 ? "Buckets" : "Containers"]
        entry = collection + [format == .s3 ? "Bucket" : "Container"]
        tokenElement = format == .s3 ? "ContinuationToken" : "NextMarker"
    }
    private(set) var buckets: [ObjectBucket] = []
    private(set) var token: String?
    private var elements: [String] = []
    private var text = ""
    private var name: String?
    private var region: String?
    private var sawBuckets = false
    private var valid = true

    static func parse(_ data: Data, format: Format) throws -> ObjectBucketPage {
        guard data.count <= S3Client.maxBody, !declaresDocumentType(data) else { throw S3Error.badResponse }
        let page = BucketListXML(format)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = page
        guard (try? STXMLReader.parse(parser)) != nil, page.valid, page.sawBuckets else { throw S3Error.badResponse }
        return ObjectBucketPage(buckets: page.buckets, next: page.token)
    }

    private func reject(_ parser: XMLParser) {
        valid = false
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        guard elements.count < 32, !elements.isEmpty || element == root else { return reject(parser) }
        if elements == entry + ["Name"] || elements == [root, tokenElement] ||
            (format == .s3 && elements == entry + ["BucketRegion"]) { return reject(parser) }
        elements.append(element)
        text = ""
        if elements == collection {
            guard !sawBuckets else { return reject(parser) }
            sawBuckets = true
        }
        if elements == entry { name = nil; region = nil }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count + string.utf8.count <= 8192 else { return reject(parser) }
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        guard elements.popLast() == element else { return reject(parser) }
        if elements == entry {
            switch element {
            case "Name":
                guard name == nil, !text.isEmpty else { return reject(parser) }
                name = text
            case "BucketRegion" where format == .s3:
                guard region == nil, RemoteServer.isValidRegion(text) else { return reject(parser) }
                region = text
            default: break
            }
        } else if elements == collection, element == entry.last {
            guard let name, buckets.count < ObjectBucketPage.limit else { return reject(parser) }
            buckets.append(ObjectBucket(name: name, region: region))
        } else if elements == [root], element == tokenElement {
            guard !sawToken, format == .azure || !text.isEmpty else { return reject(parser) }
            sawToken = true
            token = text.isEmpty ? nil : text
        }
        text = ""
    }
}
