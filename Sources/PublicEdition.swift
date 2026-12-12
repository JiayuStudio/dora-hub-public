import Foundation
import Darwin

enum PublicEdition {
    static let version = "4.0.0"
    // Resolve the real user's support directory once. Children receive an isolated HOME.
    static let library: URL = {
        if let path = ProcessInfo.processInfo.environment["DORA_PUBLIC_FIXTURE_ROOT"] {
            let value = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            let roots = [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/tmp", isDirectory: true)]
            if roots.contains(where: { root in
                let path = root.resolvingSymlinksInPath().standardizedFileURL.path
                return value.path.hasPrefix(path.hasSuffix("/") ? path : path + "/")
            }) {
                return value
            }
            fputs("测试目录须位于临时目录\n", stderr)
            exit(78)
        }
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else {
            fputs("找不到用户目录\n", stderr)
            exit(78)
        }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
            .appendingPathComponent("Library/Application Support/Dora Hub Public", isDirectory: true)
    }()
    static let clientDefaults = """
    cli_auth_credentials_store = "file"
    mcp_oauth_credentials_store = "file"
    skills.bundled.enabled = false

    """

    static var home: URL { library.appendingPathComponent("home", isDirectory: true) }
    static var codex: URL { home.appendingPathComponent(".codex", isDirectory: true) }
    static var desktop: URL { library.appendingPathComponent("Desktop", isDirectory: true) }

    static func owns(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return resolved == library.path || resolved.hasPrefix(library.path + "/")
    }

    static func prepare() throws {
        umask(0o077)
        for path in [library, home, codex, desktop] {
            guard path.standardizedFileURL.path == path.resolvingSymlinksInPath().standardizedFileURL.path else {
                throw NSError(domain: "DoraHubPublic", code: 1, userInfo: [NSLocalizedDescriptionKey:"公开版资料目录指向其他位置"])
            }
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        // Select file-backed credential stores before the first official client launch.
        let configuration = codex.appendingPathComponent("config.toml")
        if !FileManager.default.fileExists(atPath: configuration.path) {
            do { try Data(clientDefaults.utf8).write(to: configuration, options: .withoutOverwriting) }
            catch let error as CocoaError where error.code == .fileWriteFileExists { }
        }
        let incoming = ProcessInfo.processInfo.environment
        let incomingHome = incoming["CODEX_HOME"].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL }
        let target = incomingHome.flatMap { $0.path.hasPrefix(library.path + "/") ? $0 : nil } ?? codex
        for key in incoming.keys where key.hasPrefix("CODEX_API_TEST_") || key.hasSuffix("_TEST_ORIGIN") ||
            ["OPENAI_API_KEY","OPENAI_BASE_URL","CODEX_API_KEY","OPENVIKING_API_KEY","OPENVIKING_CONFIG_FILE","TEAM_REVIEW_HOME","TEAM_MODEL_LIBRARY","CODEX_DESKTOP_MCP_BINDINGS","CODEX_APP_SERVER_WS_URL"].contains(key) { unsetenv(key) }
        for key in ["CODEX_API_RUNTIME_PROFILE", "CODEX_API_RUNTIME_OPTIONS"] {
            if let path = incoming[key], !owns(path) { unsetenv(key) }
        }
        unsetenv("CODEX_API_REAL_CLI")
        for (key,value) in ["HOME":home.path,"CFFIXED_USER_HOME":home.path,"ZDOTDIR":home.path,"CODEX_HOME":target.path,
                            "CODEX_SQLITE_HOME":target.path,"DORA_PUBLIC_LIBRARY":library.path] {
            setenv(key,value,1)
        }
    }
}
