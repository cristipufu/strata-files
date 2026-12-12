import AppKit

/// The four-character codes are the public protocol in Strata.sdef. No Cocoa objects or writable properties are exported.
nonisolated enum BrowserScript: Sendable {
    case frontPane
    case windows
    case navigate([URL], ExternalLocation.Action, ExternalNavigation.Placement)

    static let suite = code("StFl")
    static let newWindow = code("NwWn")

    enum Event: String, CaseIterable {
        case frontPane = "FrPn"
        case windows = "LsBW"
        case open = "OpPa"
        case reveal = "RvPa"

        var id: AEEventID { code(rawValue) }
    }

    struct Failure: Error, Equatable {
        let number: Int32

        static let unsupported = Failure(number: Int32(errAEEventNotHandled))
        static let invalid = Failure(number: Int32(errAECoercionFail))
        static let missing = Failure(number: Int32(fnfErr))
        static let cancelled = Failure(number: Int32(userCanceledErr))
        static let failed = Failure(number: Int32(errAEEventFailed))
    }

    static func code(_ string: String) -> FourCharCode {
        string.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    init(_ event: NSAppleEventDescriptor) throws(Failure) {
        guard event.eventClass == Self.suite, let command = Event.allCases.first(where: { $0.id == event.eventID }) else {
            throw .unsupported
        }
        switch command {
        case .frontPane: self = .frontPane
        case .windows: self = .windows
        case .open, .reveal:
            guard let direct = event.paramDescriptor(forKeyword: keyDirectObject) else { throw .invalid }
            let urls = try Self.paths(direct)
            let placement = try Self.placement(event.paramDescriptor(forKeyword: Self.newWindow))
            self = .navigate(urls, command == .open ? .open : .reveal, placement)
        }
    }

    private static func placement(_ value: NSAppleEventDescriptor?) throws(Failure) -> ExternalNavigation.Placement {
        guard let value else { return .automatic }
        switch value.descriptorType {
        case typeTrue, typeFalse, typeBoolean: return value.booleanValue ? .newWindow : .frontWindow
        default: throw .invalid
        }
    }

    private static func paths(_ value: NSAppleEventDescriptor) throws(Failure) -> [URL] {
        guard value.descriptorType == typeAEList else { return [try path(value)] }
        guard value.numberOfItems > 0 else { throw .invalid }
        var urls: [URL] = []
        for index in 1...value.numberOfItems {
            guard let item = value.atIndex(index) else { throw .invalid }
            urls.append(try path(item))
        }
        return urls
    }

    private static func path(_ value: NSAppleEventDescriptor) throws(Failure) -> URL {
        switch value.descriptorType {
        case typeUnicodeText, typeUTF8Text, typeUTF16ExternalRepresentation, typeChar:
            guard let path = value.stringValue, path.hasPrefix("/"), !path.utf8.contains(0) else { throw .invalid }
            return URL(filePath: path, directoryHint: .inferFromPath)
        default:
            throw .invalid
        }
    }
}
