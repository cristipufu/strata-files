import Foundation
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

/// Server addresses as they're typed, what's refused, and what reaches ssh and the shell.
struct RemoteServerTests {
    private func parsed(_ text: String) -> RemoteServer? {
        if case .success(let server) = RemoteServer.sftp(from: text) { return server }
        return nil
    }

    @Test func readsTheUsualForms() throws {
        let full = try #require(parsed("sftp://deploy@web-1.example.com:2222/srv/app"))
        #expect(full.host == "web-1.example.com" && full.user == "deploy" && full.port == 2222 && full.path == "/srv/app")
        let short = try #require(parsed("deploy@web-1"))
        #expect(short.host == "web-1" && short.user == "deploy" && short.port == nil && short.path == nil)
        let alias = try #require(parsed("prod"))
        #expect(alias.host == "prod" && alias.user == nil)
        let ipv6 = try #require(parsed("sftp://[fe80::1]:22/"))
        #expect(ipv6.host == "fe80::1" && ipv6.port == 22 && ipv6.path == nil)
        let escaped = try #require(parsed("sftp://me@host/My%20Files"))
        #expect(escaped.path == "/My Files")
    }

    @Test func refusesWhatSSHCouldTakeForAnOption() {
        #expect(parsed("-oProxyCommand=touch /tmp/x") == nil)
        #expect(parsed("host;rm -rf ~") == nil)
        #expect(parsed("me@-p22") == nil)
        #expect(parsed("-l@host") == nil)
        #expect(parsed("sftp://host:99999") == nil)
        #expect(parsed("sftp://host:abc") == nil)
        #expect(parsed("") == nil)
        #expect(parsed("ho st") == nil)
    }

    @Test func sftpPassesTheDecodedLoginAsOneSSHArgument() throws {
        let address = "sftp://dev%40example.com@build-alias:2222/srv"
        let saved = try RemoteServer.sftpProfile(address: address, name: "Build", startFolder: "", editing: nil, saved: [])
        #expect(saved.address == address)
        #expect(saved.user == "dev@example.com" && saved.host == "build-alias" && saved.path == "/srv")
        #expect(saved.sshArguments.suffix(6) == ["-l", "dev@example.com", "-s", "--", "build-alias", "sftp"])
        #expect(saved.terminalScript(path: "/srv").contains("'-l' 'dev@example.com' '--' 'build-alias'"))
        for typed in [saved.address, "dev@example.com@build-alias:2222/srv", "ssh://dev%40example.com@build-alias:2222/srv"] {
            let reopened = try RemoteServer.sftpProfile(address: typed, name: "", startFolder: "", editing: nil, saved: [saved])
            #expect(reopened == saved)
        }
    }

    @Test func theHostComesAfterTheEndOfOptions() throws {
        let server = try #require(parsed("sftp://deploy@web-1:2222/srv"))
        let arguments = server.sshArguments
        let end = try #require(arguments.firstIndex(of: "--"))
        #expect(Array(arguments[end...]) == ["--", "web-1", "sftp"])
        #expect(arguments.contains("ForwardAgent=no") && arguments.contains("ClearAllForwardings=yes"))
        #expect(arguments.contains("-p") && arguments.contains("2222") && arguments.contains("-l") && arguments.contains("deploy"))
    }

    @Test func theTerminalScriptQuotesEverything() throws {
        let server = try #require(parsed("deploy@web-1"))
        let script = server.terminalScript(path: "/srv/my app $(rm -rf ~) `id`")
        // The remote command is one argument for this Mac's shell, with the path single-quoted inside it for the server's.
        #expect(script.contains("exec '/usr/bin/ssh' '-t' '-o' 'ForwardAgent=no' '-o' 'ForwardX11=no' '-o' 'ClearAllForwardings=yes' '-l' 'deploy' '--' 'web-1' "))
        #expect(script.contains("'cd '\\''/srv/my app $(rm -rf ~) `id`'\\'' 2>/dev/null; exec $SHELL -l'"))
        // A path that single quotes can't keep the same in every login shell (a quote, a backslash, a !) isn't gone to.
        for path in ["/srv/it's", "/srv/a\\'; id; #", "/srv/hi!", "/srv/new\nline"] {
            #expect(server.terminalScript(path: path).contains("'web-1' 'exec $SHELL -l'"))
        }
    }

    @Test func s3NeedsItsParts() {
        let base = RemoteServer(id: UUID().uuidString, kind: .s3, name: "b", host: "s3.us-east-1.amazonaws.com",
                                bucket: "my-bucket", region: "us-east-1", accessKeyID: "AKIAIOSFODNN7EXAMPLE")
        #expect(base.validate() == nil)
        var bad = base
        bad.bucket = "My_Bucket"
        #expect(bad.validate() == .bucket)
        bad = base
        bad.region = "US East"
        #expect(bad.validate() == .region)
        bad = base
        bad.host = "-evil"
        #expect(bad.validate() == .host)
        #expect(RemoteServer.isValidBucket("logs.example.com"))
        #expect(!RemoteServer.isValidBucket("a..b"))
        #expect(!RemoteServer.isValidBucket("ab"))
    }

    @Test(arguments: ["tid_Ab19", "tid_exampleKey_123", "tid_" + String(repeating: "a", count: 124),
                      "user@example.com", "build+docs@example-team.org"])
    func s3PreservesTheAccessKeyIDInDownloadLinks(_ key: String) throws {
        let server = s3Server(accessKeyID: key)
        #expect(server.validate() == nil)
        let client = try S3Client(server: server, secret: "test-only")
        defer { client.close() }
        let link = try client.downloadLink(for: "report.txt", expires: 60, date: Date(timeIntervalSince1970: 0))
        let fields = try #require(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(fields.first { $0.name == "X-Amz-Credential" }?.value == key + "/19700101/auto/s3/aws4_request")
    }

    @Test(arguments: ["s3.amazonaws.com", "S3.EU-WEST-1.AMAZONAWS.COM.", "s3-us-west-2.amazonaws.com",
                      "s3.dualstack.us-east-1.amazonaws.com", "s3.cn-north-1.amazonaws.com.cn"])
    func amazonS3NeedsAnAccessKeyIDInsteadOfAnIAMUserName(_ host: String) {
        var server = s3Server(accessKeyID: "user@example.com")
        server.host = host
        #expect(server.validate() == .accessKey)
        server.accessKeyID = "AKIAIOSFODNN7EXAMPLE"
        #expect(server.validate() == nil)
    }

    @Test(arguments: ["s3.storage.example", "ec2-1-2-3-4.eu-west-1.compute.amazonaws.com", "127.0.0.1"])
    func aCustomS3ServiceCanUseALoginAsItsAccessKeyID(_ host: String) {
        var server = s3Server(accessKeyID: "user@example.com")
        server.host = host
        #expect(server.validate() == nil)
    }

    /// The ID goes into the signed `Authorization` header, where "/", "," and "=" separate the fields.
    @Test(arguments: ["", "tid_abc", "tid_example/key", "tid_example,key", "tid_example=key", "tid_example key",
                      "tid_example\nkey", "tid_abc\u{0}def", "tid_exämple", "tid＿example", String(repeating: "a", count: 129),
                      "bad@name/host", "bad@name,host", "bad@name=host", "bad@name\r\nhost", "user%40example.com"])
    func s3RefusesWhatIsNotAnAccessKeyID(_ key: String) {
        #expect(s3Server(accessKeyID: key).validate() == .accessKey)
    }

    private func s3Server(accessKeyID: String) -> RemoteServer {
        RemoteServer(id: UUID().uuidString, kind: .s3, name: "b", host: "t3.storage.dev",
                     bucket: "my-bucket", region: "auto", accessKeyID: accessKeyID)
    }

    @Test func addressesNeverCarryASecret() {
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "w", host: "web-1", user: "deploy", port: 2222, path: "/srv")
        #expect(server.address == "sftp://deploy@web-1:2222/srv")
    }
}
