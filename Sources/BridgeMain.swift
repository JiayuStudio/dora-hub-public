import Foundation

@main struct BridgeMain {
    static func main() throws {
        do { try PublicEdition.prepare() } catch { fputs((error.localizedDescription + "\n"), stderr); exit(78) }
        let args = CommandLine.arguments
        guard (2...3).contains(args.count) else { exit(1) }
        guard args.dropFirst().filter({ !$0.hasPrefix("--") }).allSatisfy(PublicEdition.owns) else { exit(78) }
        if args[1] == "--signal-custom-review", args.count == 3 {
            Task {
                await SignalCustomReviewWorker.main(URL(fileURLWithPath: args[2]))
                exit(0)
            }
            dispatchMain()
        }
        if args[1] == "--signal-official-review", args.count == 3 {
            Task {
                await SignalOfficialReviewWorker.main(URL(fileURLWithPath: args[2]))
                exit(0)
            }
            dispatchMain()
        }
        if args[1] == "--signal-local-catalog", args.count == 3 {
            let root = URL(fileURLWithPath: args[2])
            var rows = SignalLocalCatalog.entries(root: root, template: nil)
            guard rows.contains(where: { $0["slug"] as? String == SignalLocalCatalog.defaultModel }) else { exit(3) }
            rows += ReviewModelProfile.all(root).filter { $0.enabled && $0.mode == "Offline" }
                .map { $0.catalogEntry(template: nil) }
            try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: ["models": rows]))
            return
        }
        if args[1] == "--codex-side", args.count == 3 {
            let storage = URL(fileURLWithPath: args[2], isDirectory: true)
            let worker = try Bridge(paths: AppPaths(root: storage.appendingPathComponent("Bridge")),
                                    authFile: storage.appendingPathComponent("home/.codex/auth.json"),
                                    sideLibrary: AppPaths().root)
            worker.start()
            dispatchMain()
        }
        if args[1] == "--gateway", args.count == 3 {
            let root = URL(fileURLWithPath: args[2])
            guard TeamGatewaySettings.read(root).enabled else { exit(1) }
            let worker = try Bridge(paths: LibraryStore(root: root).paths(TeamGatewaySettings.profile), gatewayMode: true)
            worker.start()
            dispatchMain()
        }
        let auth = args.count == 3 ? URL(fileURLWithPath: args[2]) : nil
        let server = try Bridge(paths: AppPaths(root: URL(fileURLWithPath: args[1])), authFile: auth)
        server.start()
        dispatchMain()
    }
}
