import Darwin
import Foundation

@main
struct CommandEnvironmentProbe {
    static func main() {
        guard CommandLine.arguments.count == 3 else { exit(2) }
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let group: URL?
        switch CommandLine.arguments[1] {
        case "missing": group = nil
        case "granted": group = root.appendingPathComponent("group", isDirectory: true)
        default: exit(2)
        }
        unsetenv("SHORTCUTS")
        unsetenv("GROUP")
        initializeCommandEnvironment(
            hostInfo: ["CFBundleName": "a-Shell-mini"], resourcePath: root.path,
            documentsUrl: root, libraryURL: root, groupURL: group
        )
        for name in ["SHORTCUTS", "GROUP"] {
            let actual = getenv(name).map { String(cString: $0) }
            guard actual == group?.path else {
                print("Unexpected \(name): \(actual ?? "<unset>")")
                exit(1)
            }
        }
        print("command-environment-\(CommandLine.arguments[1])-ok")
    }
}
