import CoreFoundation
import Darwin
import Foundation

enum ZshellProjectMCPTool: String, CaseIterable {
    case currentPane = "mcp.pane.current"
    case listPanes = "mcp.pane.list"
    case listAgents = "mcp.agent.list"

    var name: String {
        switch self {
        case .currentPane: "zshell_current_pane"
        case .listPanes: "zshell_list_panes"
        case .listAgents: "zshell_list_agents"
        }
    }

    var definition: [String: Any] {
        let description =
            switch self {
            case .currentPane: "Read metadata for the Zshell terminal that launched this server."
            case .listPanes: "Read metadata for up to 64 panes in the originating Zshell project."
            case .listAgents: "Read the status of up to 64 recognized agents in the originating Zshell project."
            }
        return [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "additionalProperties": false],
            "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false],
        ]
    }

    func read(using connection: AppConnection, projectID: UUID? = nil) throws -> ZshellJSONValue {
        let params: [String: ZshellJSONValue] = projectID.map { ["project_id": .string($0.uuidString)] } ?? [:]
        return try connection.automationRequest(method: rawValue, params: params)
    }
}

enum ZshellProjectMCPCommandLine {
    private static let maximumFrameBytes = 64 * 1024

    static func run(arguments: [String]) throws {
        if arguments == ["--help"] || arguments == ["-h"] {
            print("Usage: zshell +mcp\nServe read-only metadata for this terminal and its Zshell project over MCP stdio.")
            return
        }
        guard arguments.isEmpty else {
            throw CLIError.message("Unknown MCP argument. Run `zshell +mcp --help`.")
        }
        let connection: AppConnection
        let projectID: UUID
        do {
            connection = try AppConnection()
            let current = try ZshellProjectMCPTool.currentPane.read(using: connection)
            guard let id = current.objectValue?["project_id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                throw CLIError.message("Zshell returned an invalid project identifier.")
            }
            projectID = id
        } catch {
            throw CLIError.message(
                "Project MCP requires an open Zshell terminal with a valid automation capability. Launch the MCP client from that terminal."
            )
        }

        var server = Server(connection: connection, projectID: projectID)
        var frame = Data()
        var oversized = false
        var buffer = Data(count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw PTYMuxWire.errnoError("read MCP stdin")
            }
            if count == 0 {
                if oversized || !frame.isEmpty {
                    try write(Server.error(nil, -32700, "Incomplete MCP message."))
                }
                return
            }
            var remaining = buffer.prefix(count)
            while !remaining.isEmpty {
                let newline = remaining.firstIndex(of: 0x0A)
                let bytes = remaining[..<(newline ?? remaining.endIndex)]
                if !oversized {
                    if frame.count + bytes.count > maximumFrameBytes {
                        oversized = true
                        frame.removeAll(keepingCapacity: true)
                    } else {
                        frame.append(bytes)
                    }
                }
                guard let newline else { break }
                if oversized {
                    try write(Server.error(nil, -32700, "MCP message exceeds 64 KiB."))
                } else if let response = server.handle(frame) {
                    try write(response)
                }
                frame.removeAll(keepingCapacity: true)
                oversized = false
                remaining = remaining[remaining.index(after: newline)...]
            }
        }
    }

    private static func write(_ response: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: response, options: .withoutEscapingSlashes)
        if data.count > 2 * maximumFrameBytes {
            data = try JSONSerialization.data(
                withJSONObject: Server.error(response["id"], -32603, "MCP response exceeds 128 KiB."),
                options: .withoutEscapingSlashes)
        }
        data.append(0x0A)
        try PTYMuxWire.writeAll(data, to: STDOUT_FILENO)
    }

    private struct Server {
        private static let modernVersion = "2026-07-28"
        private static let legacyVersions = ["2025-11-25", "2025-06-18"]
        private static let versionKey = "io.modelcontextprotocol/protocolVersion"
        private static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
        private static let clientInfoKey = "io.modelcontextprotocol/clientInfo"
        private static let serverInfo = [
            "name": "zshell-project",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0",
        ]
        private static let capabilities: [String: Any] = ["tools": [String: Any]()]
        private let connection: AppConnection
        private let projectID: UUID
        private var legacyState = LegacyState.waiting

        init(connection: AppConnection, projectID: UUID) {
            self.connection = connection
            self.projectID = projectID
        }

        private enum LegacyState {
            case waiting, announced, ready
        }

        mutating func handle(_ frame: Data) -> [String: Any]? {
            guard String(data: frame, encoding: .utf8) != nil,
                let json = try? JSONSerialization.jsonObject(with: frame, options: .fragmentsAllowed)
            else {
                return Self.error(nil, -32700, "Invalid JSON.")
            }
            guard let request = json as? [String: Any],
                request["jsonrpc"] as? String == "2.0",
                let method = request["method"] as? String
            else {
                return Self.error(nil, -32600, "Invalid JSON-RPC request.")
            }
            let params = request["params"] as? [String: Any] ?? [:]
            let meta = params["_meta"] as? [String: Any] ?? [:]
            let validParams =
                (request["params"] == nil || request["params"] is [String: Any])
                && (params["_meta"] == nil || params["_meta"] is [String: Any])
            guard let id = request["id"] else {
                if method == "notifications/initialized", legacyState == .announced,
                    validParams, params.keys.allSatisfy({ $0 == "_meta" }),
                    meta[Self.versionKey] == nil
                {
                    legacyState = .ready
                }
                return nil
            }
            guard Self.isValidID(id) else {
                return Self.error(nil, -32600, "A request ID must be a string or integer.")
            }
            guard validParams else {
                return Self.error(id, -32602, "Request parameters and metadata must be objects.")
            }

            let modern =
                method == "server/discover" || meta[Self.versionKey] != nil
                || meta[Self.capabilitiesKey] != nil || meta[Self.clientInfoKey] != nil
            if modern {
                guard let version = meta[Self.versionKey] as? String,
                    meta[Self.capabilitiesKey] is [String: Any]
                else {
                    return Self.error(id, -32602, "MCP protocol version and client capabilities are required in request metadata.")
                }
                guard version == Self.modernVersion else {
                    return Self.error(
                        id, -32022, "Unsupported protocol version",
                        data: ["supported": [Self.modernVersion] + Self.legacyVersions, "requested": version])
                }
                if let clientInfo = meta[Self.clientInfoKey], !Self.isClientInfo(clientInfo) {
                    return Self.error(id, -32602, "Invalid MCP client information.")
                }
            }

            let arguments = params.filter { $0.key != "_meta" }
            var result: [String: Any]
            switch method {
            case "initialize" where !modern:
                guard legacyState == .waiting, let version = arguments["protocolVersion"] as? String,
                    arguments["capabilities"] is [String: Any],
                    Self.isClientInfo(arguments["clientInfo"]),
                    Set(arguments.keys) == ["protocolVersion", "capabilities", "clientInfo"]
                else {
                    return Self.error(id, -32602, "Invalid MCP initialization parameters or lifecycle.")
                }
                legacyState = .announced
                result = [
                    "protocolVersion": Self.legacyVersions.contains(version) ? version : Self.legacyVersions[0],
                    "capabilities": Self.capabilities,
                    "serverInfo": Self.serverInfo,
                ]
            case "ping" where !modern:
                guard arguments.isEmpty else { return Self.error(id, -32602, "Ping accepts no parameters.") }
                result = [:]
            case "server/discover":
                guard arguments.isEmpty else { return Self.error(id, -32602, "Discovery accepts no parameters.") }
                result = ["supportedVersions": [Self.modernVersion], "capabilities": Self.capabilities]
            case "tools/list", "tools/call":
                guard modern || legacyState == .ready else {
                    return Self.error(id, -32602, "Send MCP request metadata or complete initialization first.")
                }
                if method == "tools/list" {
                    // The full catalog fits on a single page, so no cursor is issued.
                    guard arguments.isEmpty else { return Self.error(id, -32602, "Invalid tool list parameters.") }
                    result = ["tools": ZshellProjectMCPTool.allCases.map(\.definition)]
                } else {
                    guard let name = arguments["name"] as? String,
                        arguments.keys.allSatisfy({ $0 == "name" || $0 == "arguments" }),
                        arguments["arguments"] == nil || (arguments["arguments"] as? [String: Any])?.isEmpty == true
                    else {
                        return Self.error(id, -32602, "These tools accept only an empty arguments object.")
                    }
                    guard let tool = ZshellProjectMCPTool.allCases.first(where: { $0.name == name }) else {
                        return Self.error(id, -32602, "Unknown project MCP tool.")
                    }
                    result = call(tool)
                }
            default:
                return Self.error(id, -32601, "Method not found.")
            }
            if modern {
                result["resultType"] = "complete"
                result["_meta"] = ["io.modelcontextprotocol/serverInfo": Self.serverInfo]
                if method == "server/discover" || method == "tools/list" {
                    result["ttlMs"] = 0
                    result["cacheScope"] = "private"
                }
            }
            return ["jsonrpc": "2.0", "id": id, "result": result]
        }

        private func call(_ tool: ZshellProjectMCPTool) -> [String: Any] {
            guard let value = try? tool.read(using: connection, projectID: projectID) else {
                return Self.toolError(
                    "The Zshell terminal is unavailable, moved to another project, or its automation capability expired. Reconnect from an open Zshell terminal."
                )
            }
            guard let data = try? JSONEncoder().encode(value), data.count <= maximumFrameBytes / 2,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return Self.toolError("Zshell returned an invalid or oversized project snapshot.")
            }
            let text = String(decoding: data, as: UTF8.self)
            return [
                "content": [["type": "text", "text": text]],
                "structuredContent": object,
            ]
        }

        private static func toolError(_ message: String) -> [String: Any] {
            ["content": [["type": "text", "text": message]], "isError": true]
        }

        private static func isClientInfo(_ value: Any?) -> Bool {
            guard let implementation = value as? [String: Any] else { return false }
            return implementation["name"] is String && implementation["version"] is String
        }

        private static func isValidID(_ id: Any) -> Bool {
            if id is String { return true }
            guard let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
            let value = number.doubleValue
            return value.isFinite && value.rounded(.towardZero) == value
        }

        static func error(_ id: Any?, _ code: Int, _ message: String, data: [String: Any]? = nil) -> [String: Any] {
            var error: [String: Any] = ["code": code, "message": message]
            error["data"] = data
            return ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": error]
        }
    }
}
