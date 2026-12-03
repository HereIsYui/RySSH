import Foundation

@main
struct SFTPConnectionFixture {
    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        let directory = URL(fileURLWithPath: arguments[4], isDirectory: true)
        var starts = 0
        let connection = SFTPConnection {
            starts += 1
            let process = Process()
            process.executableURL = URL(fileURLWithPath: arguments[1])
            process.arguments = ["--import", arguments[2], arguments[3], "sftp", "session", "fixture"]
            return process
        }
        defer { connection.close() }

        let listing = try await connection.list(".")
        precondition(listing.entries.isEmpty)
        let local = directory.appendingPathComponent("source")
        let contents = Data(repeating: 42, count: 2 * 1024 * 1024)
        try contents.write(to: local)
        let remote = listing.path + "/传输 test.bin"
        let upload = Task {
            try await connection.transfer(upload: true, remote: remote, local: local, destination: nil)
        }
        while connection.progress == nil { try await Task.sleep(for: .milliseconds(2)) }
        precondition(connection.progress?.total == Int64(contents.count))
        connection.cancel()
        do {
            try await upload.value
            fatalError("The transfer should have been cancelled")
        } catch is CancellationError {}
        let afterCancel = try await connection.list(".")
        precondition(afterCancel.entries.isEmpty)

        try await connection.transfer(upload: true, remote: remote, local: local, destination: nil)
        let afterRetry = try await connection.list(".")
        precondition(afterRetry.entries.first?.name == "传输 test.bin")
        let approved = SFTPLocalDestination(at: local)
        let replacement = Data([1, 2])
        try replacement.write(to: local, options: .atomic)
        precondition(approved != SFTPLocalDestination(at: local))
        do {
            try await connection.transfer(upload: false, remote: remote, local: local, destination: approved)
            fatalError("A replaced download destination needs fresh consent")
        } catch {
            let preserved = try Data(contentsOf: local)
            precondition(preserved == replacement)
        }
        try await connection.transfer(upload: false, remote: remote, local: local, destination: SFTPLocalDestination(at: local))
        let downloaded = try Data(contentsOf: local)
        precondition(downloaded == contents && starts == 1)

        connection.close()
        let reopened = try await connection.list(".")
        precondition(reopened.entries.count == 1 && starts == 2)
    }
}
