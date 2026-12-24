import AppKit
import SystemConfiguration

struct NearbyServer: Hashable {
    enum Service: String, CaseIterable {
        case smb = "_smb._tcp."
        case sftp = "_sftp-ssh._tcp."
        case ftp = "_ftp._tcp."
        case ftps = "_ftps._tcp."

        init?(advertisement: String) {
            let name = advertisement.lowercased()
            self.init(rawValue: name.hasSuffix(".") ? name : name + ".")
        }

        var label: String {
            switch self { case .smb: "SMB"; case .sftp: "SFTP"; case .ftp: "FTP"; case .ftps: "FTPS" }
        }
    }

    let name: String
    let type: Service
    let domain: String

    struct Endpoint: Equatable {
        let kind: ServerConnectionSettings.Kind
        let address: String
        let protection: RemoteServer.FTPProtection?
        let name: String
    }

    func resolved(host: String, port: Int) throws -> Endpoint {
        let host = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard RemoteServer.isValidHost(host), (1...65535).contains(port) else { throw POSIXError(.EINVAL) }
        let authority = (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
        switch type {
        case .smb: return Endpoint(kind: .share, address: "smb://" + authority, protection: nil, name: name)
        case .sftp: return Endpoint(kind: .sftp, address: "sftp://" + authority, protection: nil, name: name)
        case .ftp: return Endpoint(kind: .ftp, address: "ftpes://" + authority, protection: .explicit, name: name)
        case .ftps: return Endpoint(kind: .ftp, address: "ftps://" + authority, protection: .implicit, name: name)
        }
    }
}

@MainActor protocol NearbyBrowsing: AnyObject, Sendable {
    /// The name this Mac advertises its own services under, once `start` has found it out.
    var thisComputer: String? { get }
    func start(update: @escaping ([NearbyServer]) -> Void, failed: @escaping (Error) -> Void)
    /// Finishes with `CancellationError` when stopped or replaced by another resolution.
    func resolve(_ server: NearbyServer, completion: @escaping (Result<NearbyServer.Endpoint, Error>) -> Void)
    func stop()
}

extension NearbyBrowsing {
    func endpoint(of server: NearbyServer) async throws -> NearbyServer.Endpoint {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { found in resolve(server) { found.resume(with: $0) } }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
    }
}

/// Finds nothing, for windows that own their services.
@MainActor final class NoNearbyServers: NearbyBrowsing {
    let thisComputer: String? = nil
    func start(update: @escaping ([NearbyServer]) -> Void, failed: @escaping (Error) -> Void) {}
    func resolve(_ server: NearbyServer, completion: @escaping (Result<NearbyServer.Endpoint, Error>) -> Void) {
        completion(.failure(POSIXError(.ENOENT)))
    }
    func stop() {}
}

/// DNS-SD publishes names. Only the service the user picks gets resolved, and only the connection form can log in.
@MainActor final class BonjourServers: NSObject, NearbyBrowsing, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private(set) var thisComputer: String?
    private var starting: Task<Void, Never>?
    private var browsers: [NetServiceBrowser] = []
    private var servers: Set<NearbyServer> = []
    private var update: (([NearbyServer]) -> Void)?
    private var failed: ((Error) -> Void)?
    private var resolving: (service: NetService, key: NearbyServer, done: (Result<NearbyServer.Endpoint, Error>) -> Void)?

    func start(update: @escaping ([NearbyServer]) -> Void, failed: @escaping (Error) -> Void) {
        stop()
        self.update = update
        self.failed = failed
        starting = Task { [weak self] in
            let name = await Self.computerName()
            guard let self, !Task.isCancelled else { return }
            thisComputer = name
            browse()
        }
    }

    @concurrent private static func computerName() async -> String? { SCDynamicStoreCopyComputerName(nil, nil) as String? }

    private func browse() {
        for service in NearbyServer.Service.allCases {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browsers.append(browser)
            browser.searchForServices(ofType: service.rawValue, inDomain: "local.")
        }
    }

    func stop() {
        starting?.cancel()
        starting = nil
        let old = browsers
        browsers.removeAll()
        for browser in old { browser.delegate = nil; browser.stop() }
        cancelResolution()
        servers.removeAll()
        update = nil
        failed = nil
    }

    private func cancelResolution() {
        endResolution()?(.failure(CancellationError()))
    }

    private func endResolution() -> ((Result<NearbyServer.Endpoint, Error>) -> Void)? {
        let ended = resolving
        resolving = nil
        ended?.service.delegate = nil
        ended?.service.stop()
        return ended?.done
    }

    func resolve(_ server: NearbyServer, completion: @escaping (Result<NearbyServer.Endpoint, Error>) -> Void) {
        cancelResolution()
        // Give each resolution a fresh native owner. An old callback cannot finish a retry of the same name.
        let resolver = NetService(domain: server.domain, type: server.type.rawValue, name: server.name)
        resolving = (resolver, server, completion)
        resolver.delegate = self
        resolver.resolve(withTimeout: 8)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browsers.contains(where: { $0 === browser }), let type = NearbyServer.Service(advertisement: service.type) else { return }
        let key = NearbyServer(name: service.name, type: type, domain: service.domain)
        servers.insert(key)
        if !moreComing { publish() }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browsers.contains(where: { $0 === browser }), let type = NearbyServer.Service(advertisement: service.type) else { return }
        let key = NearbyServer(name: service.name, type: type, domain: service.domain)
        servers.remove(key)
        if resolving?.key == key { finish(.failure(POSIXError(.ENOENT))) }
        if !moreComing { publish() }
    }

    private func publish() {
        update?(servers.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.type.rawValue < $1.type.rawValue : order == .orderedAscending
        })
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard browsers.contains(where: { $0 === browser }) else { return }
        failed?(Self.error(errorDict))
    }

    private static func error(_ info: [String: NSNumber]) -> NSError {
        NSError(domain: NetService.errorDomain, code: info[NetService.errorCode]?.intValue ?? NetService.ErrorCode.unknownError.rawValue)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let request = resolving, request.service === sender else { return }
        guard let host = sender.hostName else { return finish(.failure(POSIXError(.ENOENT))) }
        finish(Result { try request.key.resolved(host: host, port: sender.port) })
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard resolving?.service === sender else { return }
        finish(.failure(Self.error(errorDict)))
    }

    private func finish(_ result: Result<NearbyServer.Endpoint, Error>) {
        endResolution()?(result)
    }

    isolated deinit { stop() }
}
