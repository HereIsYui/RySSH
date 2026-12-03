import Foundation

enum SSHAskpassPrompt: Equatable {
    case silent
    case trust(detail: String)
    case confirm(detail: String)
    case secret

    init(_ prompt: String, hint: String?) {
        if hint == "none" {
            self = .silent
        } else if prompt.hasPrefix("The authenticity of host "),
                  let question = prompt.range(of: "Are you sure you want to continue connecting") {
            // OpenSSH releases use both "key fingerprint is" and "key fingerprint is:".
            // Retain any warnings about known keys or DNS while omitting the input instructions.
            self = .trust(detail: String(prompt[..<question.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
        } else if hint == "confirm" {
            self = .confirm(detail: prompt)
        } else {
            self = .secret
        }
    }
}
