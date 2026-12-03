import Foundation

@main
struct TerminalEvidenceFixture {
    static func main() {
        let capture = TerminalCommandCapture(token: "fixture")
        func marker(_ text: String) -> String { "\u{1b}]783;ryssh-fixture:" + text + "\u{7}" }
        func feed(_ text: String) {
            // PTY reads need not align with escapes, metadata, or UTF-8.
            for byte in text.utf8 { capture.receive([byte]) }
        }
        func start() { capture.submitted(in: "/fixture", allowCapture: true); feed(marker("start")) }
        func end(_ command: String, repeatLine: Bool = false) {
            feed(marker(repeatLine ? "repeat:7:" : "end:7:" + Data(command.utf8).base64EncodedString()))
        }
        start()
        feed("\u{1b}[31m错误\u{1b}[0m\r\n\u{1b}]52;c;clipboard-private\u{7}Permission denied\r\n")
        feed(marker("output-end") + "theme-private")
        end("ls missing")
        precondition(capture.last?.command == "ls missing" && capture.last?.output == "错误\nPermission denied")
        precondition(capture.last?.exitCode == 7 && capture.last?.directory == "/fixture")
        start()
        feed("old evidence")
        capture.discard() // Interactive response.
        feed("do not store")
        end("cat")
        precondition(capture.last == nil && capture.generation == 2)
        start()
        feed("outside\u{1b}[?1;1049hprivate screen\u{1b}[?1049l")
        end("vim")
        precondition(capture.last == nil)
        start()
        feed("-----BEGIN OPENSSH PRIVATE KEY-----\r\n" + String(repeating: "hidden", count: 2000))
        end("fixture-diagnostic")
        precondition(capture.last?.truncated == true && capture.last?.output.contains("hidden") == false)
        start()
        feed(String(repeating: "building fixture\r\n", count: 1000) + "fatal: missing dependency")
        end("make")
        precondition(capture.last?.truncated == true && capture.last?.output.hasSuffix("fatal: missing dependency") == true)
        start()
        feed(String(repeating: "building\n", count: 2000) + "password:\nfatal: private fixture value\n")
        end("make")
        precondition(capture.last?.output.contains("private fixture value") == false)
        for cmd in [" cat private", "docker login example.invalid -p demo-value", "redis-cli -a demo-value PING",
                    "cat ~/.netrc", "cat ~/.bash_history", "kubectl get secret demo -o jsonpath='{.data.password}'"] {
            start(); feed("unlabeled-secret"); end(cmd)
            precondition(capture.last == nil, "exposed sensitive evidence")
        }
        start(); end("ls missing")
        start()
        capture.visibleCommand("ls missing")
        end("ls missing", repeatLine: true)
        precondition(capture.last?.command == "ls missing")
        start()
        capture.visibleCommand(" ls another-file")
        end("ls missing", repeatLine: true)
        precondition(capture.last == nil, "matched stale Bash history")
        let badLine = Data("echo )".utf8).base64EncodedString()
        capture.submitted(in: "/fixture", allowCapture: true)
        feed("echo )\r\nunrelated-private\r\nzsh: parse error near `)'\r\n" + marker("output-end") + "private theme")
        feed(marker("end:1:" + badLine))
        precondition(capture.last?.output == "zsh: parse error near `)'")
        capture.submitted(in: "/fixture", allowCapture: true)
        feed("shell banner, no execution evidence\r\n" + marker("end:1:" + badLine))
        precondition(capture.last == nil)
    }
}
