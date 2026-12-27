import Foundation
import Dispatch
import CrosslaneCore

struct Options {
    var port: UInt16 = 1080
    var configURL: URL?
    var checkInterfaces = false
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
        case "--check-interfaces":
            options.checkInterfaces = true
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
      crosslane-socks --check-interfaces [--config /path/to/config.json]
    Examples:
      crosslane-socks --check-interfaces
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
    if options.checkInterfaces {
        let resolver = NWInterfaceResolver()
        var unresolved: [String] = []
        var activeCount = 0
        for link in initialLinks where link.isUp && !link.interfaceName.isEmpty {
            activeCount += 1
            if let interface = resolver.resolve(named: link.interfaceName) {
                print("RESOLVED \(link.role.rawValue): \(link.interfaceName) -> NWInterface(\"\(interface.name)\")")
            } else {
                unresolved.append(link.interfaceName)
                print("UNRESOLVED \(link.role.rawValue): \(link.interfaceName)")
            }
        }
        if activeCount == 0 {
            print("No active Wi-Fi or tether interface was detected; connect the links and rerun.")
        }
        if !unresolved.isEmpty {
            FileHandle.standardError.write(Data(
                "Interface resolution failed for: \(unresolved.joined(separator: ", "))\n".utf8
            ))
            exit(2)
        }
        exit(0)
    }
    let scheduler = Scheduler(links: initialLinks, config: config)
    let interfaces = InterfaceManager()
    interfaces.setPreferredTetherInterface(config.tetherInterfaceName)
    interfaces.onUpdate = { links in scheduler.updateLinks(links) }
    interfaces.start()

    let server = SOCKS5Server(port: options.port, scheduler: scheduler)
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
