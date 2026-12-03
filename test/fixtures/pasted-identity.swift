import Foundation
import Darwin

@main
struct IdentityFixture {
    static func main() throws {
        let files = FileManager.default
        let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let inventory = base.appendingPathComponent("inventory")
        let directory = inventory.appendingPathComponent("identities")
        let content = try String(contentsOf: base.appendingPathComponent("plain"), encoding: .utf8)
        func read(_ name: String) throws -> String {
            try String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)
        }
        func create(_ text: String) throws -> PastedIdentity {
            try PastedIdentity.prepare(text, inventoryDirectory: inventory)
        }
        func expectFailure(_ action: () throws -> Void) {
            do { try action(); fatalError("unexpectedly accepted fixture") } catch {
                precondition(!error.localizedDescription.contains("-----"))
            }
        }
        func mode(_ url: URL) -> mode_t {
            var info = stat()
            precondition(lstat(url.path, &info) == 0)
            return info.st_mode & 0o777
        }

        let normalized = try create(" \t\r\n" + content.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n")
        let sibling = try create(content)
        precondition(normalized.id != sibling.id && normalized.url.lastPathComponent == normalized.id.uuidString)
        precondition(mode(directory) == 0o700 && mode(normalized.url) == 0o600)
        let saved = try String(contentsOf: normalized.url, encoding: .utf8)
        precondition(saved == content)
        sibling.retainFile()
        sibling.discard()
        precondition(files.fileExists(atPath: sibling.url.path))
        normalized.discard()
        normalized.retainFile()
        precondition(!files.fileExists(atPath: normalized.url.path))
        for name in ["protected", "pem", "protected-pem", "pkcs8", "protected-pkcs8", "gcm"] {
            let temp: PastedIdentity
            do { temp = try create(read(name)) } catch { fatalError("The generated \(name) fixture was rejected") }
            precondition(mode(temp.url) == 0o600)
            temp.discard()
        }
        var pending: PastedIdentity? = try create(content)
        let released = pending!.url
        pending = nil
        precondition(!files.fileExists(atPath: released.path))

        let sentinel = base.appendingPathComponent("unrelated")
        try Data("fixture".utf8).write(to: sentinel)
        let replaced = try create(content)
        try files.removeItem(at: replaced.url)
        try files.createSymbolicLink(at: replaced.url, withDestinationURL: sentinel)
        replaced.discard()
        precondition(files.fileExists(atPath: replaced.url.path) && files.fileExists(atPath: sentinel.path))
        try files.removeItem(at: replaced.url)
        let other = try create(content)
        try files.removeItem(at: other.url)
        try files.copyItem(at: sentinel, to: other.url)
        other.discard()
        precondition(files.fileExists(atPath: other.url.path))
        try files.removeItem(at: other.url)

        let entries = try files.contentsOfDirectory(atPath: directory.path)
        let malformed = ["", try read("plain.pub"), content + content, content + "\nother",
                         String(content.dropLast(25)), String(repeating: "x", count: 256 * 1024 + 1),
                         "-----BEGIN RSA PRIVATE KEY-----\nAAECAwQ=\n-----END RSA PRIVATE KEY-----"]
        for sample in malformed { expectFailure { _ = try create(sample) } }
        for name in ["plain", "protected", "pkcs8", "protected-pkcs8", "gcm"] {
            let lines = try read(name).split(separator: "\n")
            var payload = Data(base64Encoded: lines.dropFirst().dropLast().joined())!
            payload.removeLast(16) // A cleanly encoded but truncated container.
            let cut = [String(lines.first!), payload.base64EncodedString(), String(lines.last!)].joined(separator: "\n")
            expectFailure { _ = try create(cut) }
        }
        let afterErrors = try files.contentsOfDirectory(atPath: directory.path)
        precondition(entries == afterErrors)
        let outside = base.appendingPathComponent("outside")
        try files.createDirectory(at: outside, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let link = base.appendingPathComponent("link")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        expectFailure { _ = try PastedIdentity.prepare(content, inventoryDirectory: link) }
        expectFailure { _ = try PastedIdentity.prepare(content, inventoryDirectory: link.appendingPathComponent("nested")) }
        let unsafe = base.appendingPathComponent("unsafe")
        try files.createDirectory(at: unsafe, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.createSymbolicLink(at: unsafe.appendingPathComponent("identities"), withDestinationURL: outside)
        expectFailure { _ = try PastedIdentity.prepare(content, inventoryDirectory: unsafe) }
        let untrusted = try files.contentsOfDirectory(atPath: outside.path)
        precondition(untrusted.isEmpty)
        precondition(chmod(unsafe.path, 0o755) == 0)
        expectFailure { _ = try PastedIdentity.prepare(content, inventoryDirectory: unsafe) }
        try files.removeItem(at: sibling.url)
    }
}
