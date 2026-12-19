import Foundation

/// This is a workspace-scoped build interface, NOT a sandbox for Clang. Only
/// trusted source may be compiled: preprocessor includes can read native files.
@objc public final class CompilerOffloadBridge: NSObject {
    private static let engine = DispatchQueue(label: "minis.native-compiler", qos: .utility)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var active = false
    private static let guestWorkspace = "/var/minis/workspace"
    private static let warning = "Trusted source only: the compiler runs in the Minis app process and may read its files. It is not isolated. No artifacts are executed, installed or injected."

    private static func acquire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !active else { return false }
        active = true
        return true
    }
    private static func finish(_ value: NSDictionary, _ completion: @escaping (NSDictionary) -> Void) {
        lock.lock(); active = false; lock.unlock()
        completion(value)
    }
    private static func failure(_ action: String, _ code: String, _ message: String) -> NSDictionary {
        noff_json_error("minis-compiler", action, code, message) as NSDictionary
    }
    private struct Rejection: Error { let message: String }
    private static func reject(_ message: String) -> Rejection { Rejection(message: message) }
    // iOS /var and /private/var name the same APFS tree. Never use a broad
    // NSHomeDirectory prefix as authority to read a native path.
    private static func path(_ url: URL) -> String {
        let p = (url.path as NSString).standardizingPath
        return p.hasPrefix("/private/var/") ? String(p.dropFirst(8)) : p
    }
    private static func child(_ candidate: URL, of root: URL) -> Bool {
        path(candidate).hasPrefix(path(root) + "/")
    }
    private static func directory(_ url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw reject("Expected a real directory, not a symlink: \(url.lastPathComponent)")
        }
    }
    private static func checkPath(_ url: URL, in workspace: URL) throws {
        try directory(workspace)
        guard child(url, of: workspace) else { throw reject("Project must be a subdirectory of this session's workspace.") }
        let tail = String(path(url).dropFirst(path(workspace).count + 1))
        var cursor = workspace
        for component in tail.split(separator: "/") {
            cursor.appendPathComponent(String(component), isDirectory: true)
            try directory(cursor)
        }
    }

    @objc(executeWithAction:project:fsContext:completion:)
    public static func execute(action: String, project: String?, fsContext: UInt64,
                               completion: @escaping (NSDictionary) -> Void) {
        if action == "status" {
            Task { @MainActor in
                guard OffloadPermissionManager.shared.permissionLevel(for: "minis-compiler") != .notAllowed else {
                    completion(failure(action, NOFF_ERR_AUTHORIZATION_DENIED, "minis-compiler is disabled. Open Minis Settings > Permissions."))
                    return
                }
                engine.async {
                    let data: [String: Any] = ["engine": compiler_offload_capabilities(),
                        "transport": "in_process", "confirmation": "every_build",
                        "project_scope": guestWorkspace, "security_warning": warning,
                        "executes_artifacts": false]
                    completion(noff_json_envelope("minis-compiler", "status", data) as NSDictionary)
                }
            }
            return
        }
        // Strict context lookup: never substitute whichever chat was most
        // recently mounted, including for interactive terminals with token 0.
        guard action == "build", let supplied = project,
              let sid = MinisFsRouter.shared.sid(for: fsContext),
              let workspace = MinisFsRouter.shared.hostURL(forGuest: guestWorkspace, sid: sid) else {
            completion(failure(action, NOFF_ERR_INVALID_ARGS, "Build requires a calling session filesystem context and --project in its workspace."))
            return
        }
        guard acquire() else {
            completion(failure(action, "busy", "Another native build or confirmation is in progress. Retry after it completes."))
            return
        }
        engine.async {
            do {
                guard supplied.hasPrefix("/"), !supplied.contains("\0"),
                      !(supplied as NSString).pathComponents.contains(".."),
                      !(supplied as NSString).pathComponents.contains(".") else {
                    throw reject("Use an absolute project directory without . or .. components.")
                }
                let source: URL
                if supplied.hasPrefix(guestWorkspace + "/") {
                    guard let routed = MinisFsRouter.shared.hostURL(forGuest: supplied, sid: sid) else {
                        throw reject("Project path cannot be routed to this session.")
                    }
                    source = routed
                } else {
                    // native_offload.c already translates absolute argv values.
                    // Accept those only inside THIS context's workspace.
                    source = URL(fileURLWithPath: supplied, isDirectory: true)
                }
                try checkPath(source, in: workspace)
                let tail = String(path(source).dropFirst(path(workspace).count + 1))
                guard tail.split(separator: "/").first != ".minis-compiler" else {
                    throw reject("Compiler output directories cannot be used as source projects.")
                }
                _ = try inventory(source)
                let guestProject = guestWorkspace + "/" + tail
                Task { @MainActor in
                    // Not Allowed is enforced at dispatch as well as shell
                    // preflight, so sh/env/absolute-path spelling cannot bypass it.
                    guard OffloadPermissionManager.shared.permissionLevel(for: "minis-compiler") != .notAllowed else {
                        finish(failure(action, NOFF_ERR_AUTHORIZATION_DENIED, "minis-compiler is disabled. Open Minis Settings > Permissions."), completion)
                        return
                    }
                    let row = PendingConfigChangeItem(id: UUID().uuidString,
                        displayName: "Build native project", path: guestProject,
                        oldDisplay: "No build", newDisplay: "Compile source; write report, logs and artifacts to this session's workspace",
                        verb: "build", risk: .sensitive, readable: nil)
                    let request = PendingConfigChange(items: [row], caption: warning + "\nProject: " + guestProject)
                    let outcome = await ConfigConfirmationGate.shared.requestConfirmation(request)
                    guard case .approved(let rows) = outcome,
                          rows.count == 1, rows[0].id == row.id, rows[0].isApproved,
                          OffloadPermissionManager.shared.permissionLevel(for: "minis-compiler") != .notAllowed else {
                        finish(failure(action, NOFF_ERR_AUTHORIZATION_DENIED, "Build was not approved, timed out, or was disabled. No compiler was started."), completion)
                        return
                    }
                    engine.async {
                        let result = build(source: source, workspace: workspace, guestProject: guestProject)
                        finish(result, completion)
                    }
                }
            } catch {
                finish(failure(action, NOFF_ERR_INVALID_ARGS, (error as? Rejection)?.message ?? "Project is unavailable or unreadable."), completion)
            }
        }
    }

    // Metadata traversal is confined to the selected project. Never follow
    // symlinks, enumerate the app container, or automatically run build scripts.
    // A bounded snapshot makes the inputs independent of ordinary later edits;
    // this is not protection against hostile concurrent filesystem mutation.
    private static func inventory(_ root: URL) throws -> [URL] {
        var files: [URL] = []
        var bytes = 0
        var traversalError: Error?
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
            options: [], errorHandler: { _, error in traversalError = error; return false }) else {
            throw reject("Cannot enumerate project.")
        }
        for case let url as URL in items {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isSymbolicLink != true else { throw reject("Symlink entries are not accepted: \(url.lastPathComponent)") }
            if url.lastPathComponent == ".git", values.isDirectory == true { items.skipDescendants(); continue }
            guard values.isDirectory == true || values.isRegularFile == true else { throw reject("Special project files are not accepted.") }
            if values.isRegularFile == true {
                files.append(url)
                bytes += values.fileSize ?? 0
                guard files.count <= 512, bytes <= 32 * 1024 * 1024 else {
                    throw reject("Project exceeds the 512-file / 32 MiB source snapshot limit (excluding .git).")
                }
            }
        }
        if let error = traversalError { throw error }
        return files
    }

    private static func publicValue(_ value: Any, workspace: URL) -> Any {
        if let text = value as? String {
            // Replace the longest alias first: replacing /var inside
            // /private/var first would leave a bogus /private guest prefix.
            let canonical = path(workspace)
            return text.replacingOccurrences(of: "/private" + canonical, with: guestWorkspace)
                .replacingOccurrences(of: workspace.path, with: guestWorkspace)
                .replacingOccurrences(of: path(workspace), with: guestWorkspace)
                .replacingOccurrences(of: "/private" + NSHomeDirectory(), with: "<Minis app>")
                .replacingOccurrences(of: NSHomeDirectory(), with: "<Minis app>")
                .replacingOccurrences(of: Bundle.main.bundlePath, with: "<Minis bundle>")
        }
        if let values = value as? [Any] { return values.map { publicValue($0, workspace: workspace) } }
        if let dict = value as? [String: Any] { return dict.mapValues { publicValue($0, workspace: workspace) } }
        return value
    }

    private static func build(source: URL, workspace: URL, guestProject: String) -> NSDictionary {
        let fm = FileManager.default
        var run: URL?
        var runGuest: String?
        var response: NSDictionary
        var log = "minis-compiler: native in-process build\nProject: \(guestProject)\n\(warning)\n"
        do {
            try checkPath(source, in: workspace) // recheck after confirmation
            let parent = workspace.appendingPathComponent(".minis-compiler", isDirectory: true)
            if !fm.fileExists(atPath: parent.path) {
                try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            }
            try directory(parent)
            let id = UUID().uuidString.lowercased()
            let folder = parent.appendingPathComponent(id, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            run = folder
            runGuest = guestWorkspace + "/.minis-compiler/" + id
            // The engine makes a descriptor-relative, no-follow, hashed source
            // snapshot and validates MobileCompiler.json's strict allowlist.
            // Do not duplicate that with an unsafe recursive Foundation copy.
            var error: NSError?
            let raw = compiler_offload_build(source.path, folder.path, &error)
            let result = raw as? [String: Any] ?? [:]
            let success = error == nil && result["success"] as? Bool == true
            if let logPath = result["logPath"] as? String {
                let url = URL(fileURLWithPath: logPath)
                if child(url, of: folder) {
                    try checkPath(url.deletingLastPathComponent(), in: workspace)
                    let attrs = try fm.attributesOfItem(atPath: url.path)
                    if attrs[.type] as? FileAttributeType == .typeRegular {
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        let bytes = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
                        log += String(decoding: bytes, as: UTF8.self)
                        if (attrs[.size] as? NSNumber)?.intValue ?? 0 > bytes.count {
                            log += "\n[CLI log truncated to 4 MiB; see engine logPath.]\n"
                        }
                    }
                }
            }
            let engineError = result["error"] as? [String: Any]
            let message = error?.localizedDescription ?? engineError?["message"] as? String
                ?? "Native compilation failed; inspect the session report and log."
            let body: [String: Any] = ["project": guestProject,
                "build_directory": runGuest!, "report_path": runGuest! + "/report.json",
                "log_path": runGuest! + "/log.txt", "engine": publicValue(result, workspace: workspace),
                "executed_artifacts": false]
            if success {
                response = noff_json_envelope("minis-compiler", "build", body) as NSDictionary
                log += "\nBuild succeeded; artifacts were not executed.\n"
            } else {
                // Engine preflight failures are code 30; non-nil reports can
                // represent failure and MUST NOT be treated as success.
                let unavailable = engineError?["code"] as? Int == 30
                let envelope = failure("build", unavailable ? NOFF_ERR_NOT_AVAILABLE : NOFF_ERR_INTERNAL_ERROR, message)
                let enriched = envelope.mutableCopy() as! NSMutableDictionary
                enriched["data"] = body
                response = enriched
                log += "\nBuild failed: \(message)\n"
            }
        } catch {
            log += "Build stopped: \((error as? Rejection)?.message ?? error.localizedDescription)\n"
            response = failure("build", NOFF_ERR_INTERNAL_ERROR, "Build stopped; no artifacts were executed.")
            if let runGuest {
                let enriched = response.mutableCopy() as! NSMutableDictionary
                enriched["data"] = ["report_path": runGuest + "/report.json", "log_path": runGuest + "/log.txt"]
                response = enriched
            }
        }
        if let run {
            do {
                let safeLog = publicValue(log, workspace: workspace) as! String
                try safeLog.write(to: run.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
                let report = publicValue(response, workspace: workspace)
                let bytes = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try bytes.write(to: run.appendingPathComponent("report.json"), options: .atomic)
            } catch {
                return failure("build", NOFF_ERR_INTERNAL_ERROR,
                    "Build ended but report/log persistence failed. Do not assume success or retry automatically.")
            }
        }
        return publicValue(response, workspace: workspace) as? NSDictionary ?? response
    }
}
