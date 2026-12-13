import Darwin
import Foundation

private let usage = """
Usage:
  petctl show ID [--kind info|done|waiting|error] [--source SOURCE] --text TEXT
  petctl dismiss ID
  petctl --help

Pet must already be running. By default, kind is info and source is empty.
"""

private struct UsageError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

private func parse(_ arguments: [String]) throws -> MessageRequest {
    guard arguments.count >= 2 else { throw UsageError("A command and ID are required.") }
    let id = arguments[1]
    switch arguments[0] {
    case "dismiss":
        guard arguments.count == 2 else { throw UsageError("dismiss takes exactly one ID.") }
        return .dismiss(id: id)
    case "show":
        var kind: MessageKind = .info
        var source = ""
        var text: String?
        var seen: Set<String> = []
        var index = 2
        while index < arguments.count {
            let flag = arguments[index]
            guard flag == "--kind" || flag == "--source" || flag == "--text" else {
                throw UsageError("Unknown show option.")
            }
            guard seen.insert(flag).inserted else { throw UsageError("A show option was repeated.") }
            guard index + 1 < arguments.count else { throw UsageError("A show option is missing its value.") }
            let value = arguments[index + 1]
            switch flag {
            case "--kind":
                guard let parsed = MessageKind(rawValue: value) else {
                    throw UsageError("Kind must be info, done, waiting, or error.")
                }
                kind = parsed
            case "--source": source = value
            default: text = value
            }
            index += 2
        }
        guard let text else { throw UsageError("show requires --text TEXT.") }
        return .show(id: id, kind: kind, source: source, text: text)
    default:
        throw UsageError("Unknown command.")
    }
}

private func run(_ arguments: [String]) -> Int32 {
    if arguments == ["codex-hook"] {
        CodexHook.forward()
        return 0 // A missing desktop pet must never affect the Codex turn.
    }
    if arguments == ["--help"] || arguments == ["-h"] {
        print(usage)
        return 0
    }
    do {
        try LocalMessageTransport.sendRequest(parse(arguments))
        return 0
    } catch let error as UsageError {
        fputs("petctl: \(error.localizedDescription)\n", stderr)
        fputs("See petctl --help.\n", stderr)
        return 2
    } catch let error as MessageRejection {
        fputs("petctl: \(error.localizedDescription)\n", stderr)
        return 2
    } catch {
        fputs("petctl: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

exit(run(Array(CommandLine.arguments.dropFirst())))
