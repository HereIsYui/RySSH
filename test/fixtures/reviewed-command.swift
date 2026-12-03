import Foundation

@main
enum ReviewedCommandFixture {
    static func main() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        let route = ReviewedSSHRoute(arguments: ["-s"], environment: [:])
        func run(_ command: String) async throws -> RemoteCommandResult {
            try await ReviewedCommandRunner.run(command, route: route, executable: shell)
        }
        let ranked = try await run("printf '%s\\n' 'two words' 'one' | head -n 1")
        precondition(ranked.stdout == "two words\n" && ranked.stderr.isEmpty && ranked.exitCode == 0)
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("ryssh '目录' " + UUID().uuidString)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: place) }
        let here = try await ReviewedCommandRunner.run("pwd", route: route, directory: place.path, executable: shell)
        precondition(here.stdout.trimmingCharacters(in: .newlines) == place.path && here.exitCode == 0)
        let gone = try await ReviewedCommandRunner.run("echo wrong; echo directory", route: route,
                                                        directory: place.path + "/missing", executable: shell)
        precondition(gone.exitCode != 0 && gone.stdout.isEmpty)
        let apostrophe = try await run("printf \"%s\" \"a'b & c\"")
        precondition(apostrophe.stdout == "a'b & c")
        let failed = try await run("printf 'error text' >&2; exit 255")
        precondition(failed.stderr == "error text" && failed.exitCode == 255)
        let noInput = try await run("cat; printf 'done'")
        precondition(noInput.stdout == "done")
        let large = try await run("head -c 49152 /dev/zero | tr '\\000' x; head -c 49152 /dev/zero | tr '\\000' e >&2; exit 7")
        precondition(large.stdout == String(repeating: "x", count: 16384))
        precondition(large.stderr == String(repeating: "e", count: 16384))
        precondition(large.truncated && large.exitCode == 7)
        let exact = try await run("head -c 16384 /dev/zero | tr '\\000' e >&2")
        precondition(exact.stderr.utf8.count == 16384 && !exact.truncated)
        for bad in ["ps\nwhoami", "echo \u{202e} test", "echo\tbad", "", String(repeating: "x", count: 4097)] {
            do { _ = try await run(bad); fatalError("invalid command accepted") } catch { }
        }
        let refused = ReviewedSSHRoute(arguments: ["-c","echo 'Permission denied (publickey).' >&2; exit 255"], environment: [:])
        do { _ = try await ReviewedCommandRunner.run("ps", route: refused, executable: shell); fatalError("authentication succeeded") }
        catch { precondition(error.localizedDescription.contains("认证失败")) }

        let active = Task { try await run("sleep 4") }
        try await Task.sleep(for: .milliseconds(60))
        active.cancel()
        do { _ = try await active.value; fatalError("cancel failed") } catch is CancellationError { }
        // The proxy child keeps standard streams open after its parent exits.
        // Timeout must stop draining without signalling the dead leader.
        let pending = ReviewedSSHRoute(arguments: ["-c","sleep 3 & exit 0"], environment: [:])
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await ReviewedCommandRunner.run("ps", route: pending, executable: shell, timeout: .milliseconds(100))
            fatalError("missing timeout")
        } catch { precondition(error.localizedDescription.contains("超时")) }
        precondition(clock.now - start < .seconds(2))
    }
}
