import AppKit
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataArchives
@testable import StrataFiles

@MainActor struct CustomActionRunnerTests {
    private func program(_ tree: TestTree, name: String = "command", contents: String) throws -> URL {
        let url = tree.url(name)
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    @Test func chosenLinkKeepsItsSpellingAndRequiresReviewOfAChangedProgram() async throws {
        let tree = try TestTree("plain", "linked -> v1", "broken -> missing", "dir/")
        let script = "#!/bin/sh\nexit 0\n"
        let first = try program(tree, name: "v1", contents: script)
        _ = try program(tree, name: "v2", contents: script)
        _ = try program(tree, name: "bad", contents: "echo hello\n")
        try Data(script.utf8).write(to: tree.url("plain"))
        let targets = ActionTargets.system
        for (invalid, reason) in [("plain", ActionError.permission), ("bad", .tool), ("broken", .missingTool),
                                  ("dir", .tool), ("missing", .missingTool)] {
            await #expect(throws: reason) { _ = try await targets.inspect(tree.url(invalid)) }
        }
        let link = tree.url("linked")
        let chosen = try await targets.inspect(link)
        #expect(chosen.path == link.path && chosen.resolvedPath == first.path)
        #expect(try await targets.verify(.tool(chosen)) == .tool(chosen))
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: first)
        await #expect(throws: ActionError.self) { _ = try await targets.verify(.tool(chosen)) }
        try FileManager.default.removeItem(at: link)
        try tree.add(["linked -> v2"])
        let updated = try await targets.inspect(link)
        #expect(updated.digest == chosen.digest && updated.resolvedPath != chosen.resolvedPath)
        await #expect(throws: ActionError.self) { _ = try await targets.verify(.tool(chosen)) }
        #expect(try await targets.verify(.tool(updated)) == .tool(updated))
        let echo = try await targets.inspect(URL(filePath: "/bin/echo"))
        #expect(echo.digest.count == 32)
        #expect(tree.snapshot() == ["bad", "broken -> missing", "dir/", "linked -> v2", "plain", "v1", "v2"])
    }

    @Test func aRecordingToolGetsOneOrderedArgumentPerPathWithOriginalBytes() async throws {
        let tree = try TestTree("a", "ab", "a.txt", "folder/a")
        let command = try program(tree, contents: "#!/bin/sh\nprintf '<%s>\\n' \"$@\"\n")
        let tool = try await ActionTargets.system.inspect(command)
        let names = ["a", "folder", "folder/a", "-name", "a & b", "a\nb", "\"quoted\" '", "café", "cafe\u{301}", "$(printf abc)", "*"]
        let paths = names.map { tree.root.path + "/" + $0 }
        let invocation = try ActionInvocation(target: .tool(tool), paths: paths)
        let before = tree.snapshot()
        let report = try await ActionRunner.system.run(invocation)
        let expected = paths.map { "<" + $0 + ">\n" }.joined()
        #expect(report.failure == nil)
        #expect(try #require(report.details).utf8.elementsEqual(expected.utf8))
        #expect(tree.snapshot() == before)
    }

    @Test func shortcutIdentitySurvivesRenamingButCannotBeReboundByName() async throws {
        let first = UUID(), second = UUID()
        let list = Data("Photos (2) (\(first.uuidString))\nPhotos (2) (\(second.uuidString))\n".utf8)
        let parsed = try ActionShortcuts.parse(list)
        try #require(parsed.count == 2)
        #expect(parsed.map(\.id) == [first, second])
        #expect(parsed.map(\.name) == ["Photos (2)", "Photos (2)"])
        #expect(throws: ActionError.self) { try ActionShortcuts.parse(list + list) }
        #expect(throws: ActionError.self) { try ActionShortcuts.parse(Data("Photos (invalid)".utf8)) }
        #expect(throws: ActionError.self) { try ActionShortcuts.parse(Data([0xff])) }
        let withEmoji = Data("👩‍💻 Build (\(first.uuidString))\n".utf8)
        #expect(try ActionShortcuts.parse(withEmoji).first?.name == "👩‍💻 Build")
        #expect(try ActionShortcuts.parse(Data()).isEmpty)
        let renamed = CustomAction.Shortcut(id: second, name: "Updated")
        let targets = ActionTargets(inspect: ActionTargets.unavailable.inspect, shortcuts: { [renamed] })
        #expect(try await targets.verify(.shortcut(parsed[1])) == .shortcut(renamed))
        let newWithSameName = ActionTargets(inspect: ActionTargets.unavailable.inspect, shortcuts: { [parsed[0]] })
        await #expect(throws: ActionError.self) { _ = try await newWithSameName.verify(.shortcut(parsed[1])) }
        let paths = ["/one/a", "/two/a"]
        let invocation = try ActionInvocation(target: .shortcut(renamed), paths: paths)
        #expect(invocation.executable == "/usr/bin/shortcuts")
        #expect(invocation.arguments == ["run", second.uuidString, "--input-path", "/one/a", "/two/a"])
        #expect(invocation.isShortcut && invocation.count == 2)
    }

    @Test func shortcutOutputRequiresWholeIdentifiersAndFitsWithinTheReadLimit() throws {
        let id = UUID()
        let record = Data("Build (\(id.uuidString.lowercased()))\n".utf8)
        let limit = 1 << 20
        let exact = record + Data(repeating: 10, count: limit - record.count)
        #expect(try ActionShortcuts.parse(exact).map(\.id) == [id])
        #expect(throws: ActionError.shortcut) { try ActionShortcuts.parse(exact + Data([10])) }
        let invalid = Data("Other (\(UUID().uuidString)\0extra)\n".utf8)
        #expect(throws: ActionError.shortcut) { try ActionShortcuts.parse(record + invalid) }
    }

    @Test func acceptsTheLastByteOfTheArgumentBudgetAndRefusesOneMore() throws {
        let target = CustomAction.Target.tool(ActionFixtures.tool)
        let component = String(repeating: "a", count: 170)
        let path = "/" + component + "/" + component + "/" + String(component.dropLast(2))
        let paths = Array(repeating: path, count: 256)
        #expect(paths.reduce(0) { $0 + $1.utf8.count + 1 } == 128 << 10)
        #expect(try ActionInvocation(target: target, paths: paths).arguments == paths)
        let oversized = [path + "a"] + paths.dropFirst()
        #expect(throws: ActionError.tooMany) { try ActionInvocation(target: target, paths: Array(oversized)) }
    }

    @Test func rejectsUnrepresentableAndOversizedArgumentsAsAUnit() throws {
        let target = CustomAction.Target.tool(ActionFixtures.tool)
        for paths in [[], ["/"], ["relative"], ["/good", "/bad\0name"], ["/a/../b"], Array(repeating: "/one", count: 257),
                      Array(repeating: "/" + String(repeating: "x", count: 750), count: 200)] {
            #expect(throws: ActionError.self) { try ActionInvocation(target: target, paths: paths) }
        }
    }

    @Test func diagnosticCaptureDrainsBothFullPipesAndKeepsTheOriginalOverflowPolicyForOtherCallers() async throws {
        let tree = try TestTree()
        let options = ActionRunner.options(home: tree.root.path, temporary: tree.root.path)
        let command = """
        i=0
        while [ "$i" -lt 4096 ]; do
            printf '%064d' 1
            printf '%064d' 2 >&2
            i=$((i + 1))
        done
        exit 17
        """
        let result = try await ProcessRunner.run("/bin/sh", ["-c", command], timeout: 15, options: options)
        #expect(result.status == 17 && !result.timedOut && !result.terminatedBySignal && !result.failed)
        #expect(result.truncated && result.diagnosticsTruncated)
        #expect(result.output.count == 16 << 10 && result.diagnostics.count == 16 << 10)
        #expect(result.output.last == UInt8(ascii: "1") && result.diagnostics.last == UInt8(ascii: "2"))
        let report = ActionReport(result, shortcut: false)
        #expect(report.failure?.localizedDescription == ActionError.exit(17).localizedDescription)
        #expect(report.details?.contains(String(localized: "Output truncated")) == true)
        let capped = try await ProcessRunner.run("/usr/bin/printf", ["1234"], timeout: 3, options: .init(outputLimit: 2))
        #expect(capped.output == Data("12".utf8) && capped.truncated)
        #expect(tree.snapshot().isEmpty)
    }

    @Test func malformedLaunchValuesAreRejectedBeforeDispatchOrCStringConversion() async throws {
        for timeout: TimeInterval in [-1, .nan, .infinity, .greatestFiniteMagnitude] {
            await #expect(throws: POSIXError(.EINVAL)) {
                _ = try await ProcessRunner.run("/usr/bin/true", [], timeout: timeout)
            }
        }
        for options in [ProcessRunner.Options(workingDirectory: "relative"),
                        .init(workingDirectory: "/tmp\0other"), .init(environment: ["LANG": "en\0other"])] {
            await #expect(throws: POSIXError(.EINVAL)) {
                _ = try await ProcessRunner.run("/usr/bin/true", [], timeout: 3, options: options)
            }
        }
        for (command, argument) in [("/bin/echo\0more", "ok"), ("/bin/echo", "one\0more")] {
            await #expect(throws: POSIXError(.EINVAL)) {
                _ = try await ProcessRunner.run(command, [argument], timeout: 3, options: .init(output: .diagnostics))
            }
        }
    }

    @Test func aCallerCanStillCollectStandardErrorSeparatelyAndOwnsItsWriter() async throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let options = ProcessRunner.Options(output: .limited(standardError: writer))
        let result = try await ProcessRunner.run("/bin/sh", ["-c", "printf kept; printf separate >&2"], timeout: 5, options: options)
        try writer.write(contentsOf: Data("!".utf8))
        try writer.close()
        let data = try pipe.fileHandleForReading.readToEnd()
        #expect(data == Data("separate!".utf8))
        #expect(result.output == Data("kept".utf8) && result.diagnostics.isEmpty && result.status == 0)
    }

    @Test func stopStillReachesAChildThatHasClosedBothOutputStreams() async throws {
        let ready = Pipe()
        let input = ready.fileHandleForReading
        let task = Task {
            let command = "exec >/dev/null 2>&1; printf ready >&3; exec /bin/sleep 30"
            return try await ProcessRunner.run("/bin/sh", ["-c", command], timeout: 10, file: ready.fileHandleForWriting,
                                               options: .init(output: .diagnostics))
        }
        let launched = await OwnThread.run {
            var watched = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
            return poll(&watched, 1, 5_000) == 1 && watched.revents & Int16(POLLIN) != 0
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        try #require(launched)
        try ready.fileHandleForWriting.close()
        #expect(try input.readToEnd() == Data("ready".utf8))
    }

    @Test func aChildsFinalOutputDoesNotWaitForInheritedWritersToClose() throws {
        let output = Pipe(), errors = Pipe()
        try output.fileHandleForWriting.write(contentsOf: Data("ok".utf8))
        try errors.fileHandleForWriting.write(contentsOf: Data("warning".utf8))
        var streams = DiagnosticStreams(output: output.fileHandleForReading.fileDescriptor,
                                        errors: errors.fileHandleForReading.fileDescriptor, limit: 6)
        try streams.finish()
        #expect(streams.output.bytes == Data("ok".utf8) && !streams.output.truncated)
        #expect(streams.errors.bytes == Data("warnin".utf8) && streams.errors.truncated)
        try output.fileHandleForWriting.close()
        try errors.fileHandleForWriting.close()
        try streams.finish()
        #expect(streams.output.descriptor < 0 && streams.errors.descriptor < 0)
    }

    @Test func aTruncatedMultibyteCharacterDoesNotLoseTheResultOrInventAReplacement() {
        var output = Data("Café ".utf8)
        output.append(contentsOf: "한".utf8.dropLast())
        var result = ProcessRunner.Result(output: output, status: SIGTERM, timedOut: false, truncated: true)
        result.terminatedBySignal = true
        let report = ActionReport(result, shortcut: false)
        #expect(report.failure == .signal(Int(SIGTERM)))
        #expect(report.details == "Café \n" + String(localized: "Output truncated"))
        result.truncated = false
        #expect(ActionReport(result, shortcut: false).details == nil)
    }

    @Test func warningsSurviveSuccessWhileShortcutResultsAndBinaryDataAreDiscarded() async throws {
        let tree = try TestTree()
        let options = ActionRunner.options(home: tree.root.path, temporary: tree.root.path)
        let command = "printf '%s' \"$PWD\"; printf 'warning' >&2"
        let result = try await ProcessRunner.run("/bin/sh", ["-c", command], timeout: 3, options: options)
        #expect(result.status == 0 && result.output == Data(tree.root.path.utf8))
        #expect(ActionReport(result, shortcut: false).details == tree.root.path + "\n\nwarning")
        #expect(ActionReport(result, shortcut: true).details == "warning")
        var binary = result
        binary.output = Data([0, 0x41])
        binary.diagnostics = Data([0xff, 0x20])
        #expect(ActionReport(binary, shortcut: false).details == nil)
        let timedOut = try await ProcessRunner.run("/bin/sleep", ["5"], timeout: 0.1, options: options)
        #expect(timedOut.timedOut)
        #expect(ActionReport(timedOut, shortcut: false).failure?.localizedDescription == ActionError.timedOut.localizedDescription)
        let task = Task { try await ProcessRunner.run("/bin/sleep", ["5"], timeout: 3, options: options) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        await #expect(throws: POSIXError.self) {
            _ = try await ProcessRunner.run(tree.url("missing").path, [], timeout: 3, options: options)
        }
        #expect(tree.snapshot().isEmpty)
    }
}
