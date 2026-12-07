import Foundation

/// Binds native checkpoints to the terminal scene they came from. Only registered
/// commands may construct a resume invocation; saved shell text is never replayed.
final class InteractiveCommandRestoration: @unchecked Sendable {
    struct Invocation: Sendable {
        let command: String
        let workingDirectory: String
    }

    private struct Rule: Sendable {
        let accepts: @Sendable ([Substring]) -> Bool
        let resume: @Sendable (String) -> String?
    }

    private static let rules = [
        "codex": Rule(accepts: { arguments in
            arguments.isEmpty || (arguments.count == 2 && arguments[0] == "resume"
                                  && UUID(uuidString: String(arguments[1])) != nil)
        }, resume: { token in
            guard UUID(uuidString: token) != nil else { return nil }
            return "codex resume \(token.lowercased())"
        })
    ]
    private static let notification = Notification.Name("AsheKube.app.a-Shell.InteractiveCommandCheckpoint")

    private let lock = NSLock()
    private var terminalContext: UInt?
    private var workingDirectory: String?
    private var checkpoint: [String: String]?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: Self.notification, object: nil, queue: nil) { [weak self] notification in
            guard let self, let context = notification.userInfo?["context"] as? UInt,
                  let command = notification.userInfo?["command"] as? String,
                  let rule = Self.rules[command] else { return }
            self.lock.withLock {
                guard self.terminalContext == context else { return }
                if let token = notification.userInfo?["token"] as? String, rule.resume(token) != nil,
                   let workingDirectory = self.workingDirectory {
                    self.checkpoint = ["command": command, "token": token, "cwd": workingDirectory]
                } else if self.checkpoint?["command"] == command {
                    self.checkpoint = nil
                }
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func bind(to context: UnsafeRawPointer?, workingDirectory: String?) {
        lock.withLock {
            terminalContext = context.map { UInt(bitPattern: $0) }
            self.workingDirectory = workingDirectory
            checkpoint = nil
        }
    }

    static func checkpointURL(for sceneIdentifier: String) -> URL? {
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let name = sceneIdentifier.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return directory.appendingPathComponent("InteractiveCommandRestoration", isDirectory: true)
            .appendingPathComponent(name + ".plist")
    }

    func save(to file: URL, runningCommand: String, workingDirectory: String? = nil) {
        guard UserDefaults.standard.bool(forKey: "restart_vim") else {
            Self.discard(at: file)
            return
        }
        let arguments = runningCommand.split(whereSeparator: \.isWhitespace)
        guard let checkpoint = resumeCheckpoint(for: runningCommand, arguments: arguments, workingDirectory: workingDirectory) else {
            Self.discard(at: file)
            return
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(checkpoint).write(to: file, options: .atomic)
        } catch {
            Self.discard(at: file)
            NSLog("Could not save interactive command checkpoint")
        }
    }

    private func resumeCheckpoint(for commandLine: String, arguments: [Substring], workingDirectory: String?) -> [String: String]? {
#if NVIM_EMBEDDED
        if let command = Self.neovimInvocation(commandLine), let workingDirectory, workingDirectory.hasPrefix("/") {
            return ["command": "nvim", "token": command, "cwd": workingDirectory]
        }
#endif
        guard let command = arguments.first.map(String.init),
              let rule = Self.rules[command], rule.accepts(Array(arguments.dropFirst())),
              let native = lock.withLock({ checkpoint }), native["command"] == command else { return nil }
        return native
    }

    static func consume(from file: URL) -> Invocation? {
        guard UserDefaults.standard.bool(forKey: "restart_vim") else {
            discard(at: file)
            return nil
        }
        guard let data = try? Data(contentsOf: file), discard(at: file),
              let checkpoint = try? PropertyListDecoder().decode([String: String].self, from: data),
              let command = checkpoint["command"], let token = checkpoint["token"],
              let workingDirectory = checkpoint["cwd"], workingDirectory.hasPrefix("/"),
              !workingDirectory.utf8.contains(0) else { return nil }
#if NVIM_EMBEDDED
        if command == "nvim" {
            guard let invocation = neovimInvocation(token) else { return nil }
            return Invocation(command: invocation, workingDirectory: workingDirectory)
        }
#endif
        guard let resume = rules[command]?.resume(token) else { return nil }
        return Invocation(command: resume, workingDirectory: workingDirectory)
    }

#if NVIM_EMBEDDED
    // Only reopen plain file operands. A session file can source commands and
    // may have changed since the user explicitly opened it.
    private static func neovimInvocation(_ text: String) -> String? {
        let words = text.split(separator: " ")
        guard words.first == "nvim" else { return nil }
        guard words.dropFirst().allSatisfy({ file in
            let path = file.hasPrefix("~/") ? file.dropFirst(2) : file
            return !path.isEmpty && file.first != "-" && path.utf8.allSatisfy {
                switch $0 {
                case 45, 46, 47, 48...57, 65...90, 95, 97...122: true
                default: false
                }
            }
        }) else { return nil }
        return words.joined(separator: " ")
    }
#endif

    // The previous UIKit restoration snapshot can survive SIGKILL even after command exit.
    // Keep this one-shot checkpoint separate so completion can remove it before showing the prompt.
    @discardableResult
    static func discard(at file: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch CocoaError.fileNoSuchFile {
            return false
        } catch {
            NSLog("Could not remove interactive command checkpoint")
            return false
        }
    }
}
