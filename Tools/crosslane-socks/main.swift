import Foundation
import Dispatch
import CrosslaneCore

struct Options {
    var port: UInt16 = 1080
    var configURL: URL?
    var help = false
}

func parseOptions() throws -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--help", "-h":
            options.help = true
        case "--port":
            guard let value = arguments.first, let port = UInt16(value), port > 0 else {
                throw SOCKSError.invalidMessage
            }
            options.port = port
            arguments.removeFirst()
        case "--config":
            guard let value = arguments.first else { throw SOCKSError.invalidMessage }
            options.configURL = URL(fileURLWithPath: value)
            arguments.removeFirst()
        default:
            throw SOCKSError.invalidMessage
        }
    }
    return options
}

func printUsage() {
    print("""
    CrossLane SOCKS5 test harness (loopback only)
      crosslane-socks [--port 1080] [--config /path/to/config.json]
    Example:
      curl --socks5-hostname 127.0.0.1:1080 https://api.ipify.org
    """)
}

do {
    let options = try parseOptions()
    if options.help {
        printUsage()
        exit(0)
    }
    let config: Config
    if let url = options.configURL {
        config = try Config.decode(from: Data(contentsOf: url))
    } else {
        config = try Config().validated()
    }
    let detector = InterfaceRoleDetector()
    let initialLinks = detector.links(
        from: SystemInterfaceEnumerator.enumerate(),
        preferredTetherName: config.tetherInterfaceName
    )
    let scheduler = Scheduler(links: initialLinks, config: config)
    let interfaces = InterfaceManager()
    interfaces.setPreferredTetherInterface(config.tetherInterfaceName)
    interfaces.onUpdate = { links in scheduler.updateLinks(links) }
    interfaces.start()

    let server = try SOCKS5Server(port: options.port, scheduler: scheduler)
    try server.start()
    print("CrossLane SOCKS5 listening on 127.0.0.1:\(options.port)")
    print("Loopback only; stop with Ctrl-C.")
    print("Press Ctrl-C to stop. Benchmark data uses your real network links.")
    dispatchMain()
} catch {
    FileHandle.standardError.write(Data("crosslane-socks: \(error.localizedDescription)\n".utf8))
    printUsage()
    exit(1)
}
