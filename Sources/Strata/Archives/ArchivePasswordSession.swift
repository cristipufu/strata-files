/// Credentials belong to one archive in one preview or extraction job.
@MainActor package final class ArchivePasswordSession {
    package struct Challenge {
        package let name: String
        package let retrying: Bool

        package init(name: String, retrying: Bool) {
            self.name = name
            self.retrying = retrying
        }
    }

    package typealias Prompt = @MainActor (Challenge) async -> String?
    private static let maximumAttempts = 3
    private let name: String
    private var password: String?
    private var active = true

    package init(name: String) { self.name = name }

    package func invalidate() {
        active = false
        password = nil
    }

    package func checkActive() throws {
        try Task.checkCancellation()
        guard active else { throw CancellationError() }
    }

    package func perform<T>(asking prompt: Prompt?, _ operation: (String?) async throws -> T) async throws -> T {
        var attempts = 0
        var supplied = password
        while true {
            try checkActive()
            do {
                let result = try await operation(supplied)
                if active { password = supplied }
                return result
            } catch ArchiveReadError.password {
                try checkActive()
                guard let prompt else { throw ArchiveReadError.password }
                if password == supplied { password = nil }
                guard attempts < Self.maximumAttempts else { throw ArchiveReadError.password }
                attempts += 1
                let answer = await prompt(Challenge(name: name, retrying: supplied != nil))
                try checkActive()
                guard let answer else { throw CancellationError() }
                supplied = answer
            }
        }
    }
}
