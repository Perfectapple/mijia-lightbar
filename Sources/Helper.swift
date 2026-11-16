import Foundation

enum HelperError: Error {
    case authRequired
    case message(String)

    var text: String {
        switch self {
        case .authRequired: return "需要重新登录"
        case .message(let m): return m
        }
    }
}

/// Runs helper.py (mijiaAPI) as a child process and exchanges one JSON object per line with it.
final class Helper {
    static let runtimeDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Lightbar")
    /// The interpreter shipped inside the app; a development build falls back to a local venv.
    static var pythonURL: URL {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("python/bin/python3.12")
            if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        }
        return runtimeDir.appendingPathComponent("venv/bin/python")
    }

    static var scriptURL: URL? {
        if let p = ProcessInfo.processInfo.environment["LIGHTBAR_HELPER"] { return URL(fileURLWithPath: p) }
        return Bundle.main.url(forResource: "helper", withExtension: "py")
    }

    typealias Completion = (Result<Any, HelperError>) -> Void

    var onEvent: (([String: Any]) -> Void)?
    var onExit: (() -> Void)?

    private let mock: Bool
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var nextID = 1
    private var callbacks: [Int: Completion] = [:]

    init(mock: Bool) { self.mock = mock }

    /// Returns a user-facing reason when the helper cannot be started.
    func start() -> String? {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: Helper.pythonURL.path) else {
            return "应用不完整：缺少内置的 Python 运行环境"
        }
        try? fm.createDirectory(at: Helper.runtimeDir, withIntermediateDirectories: true)
        guard let script = Helper.scriptURL, fm.fileExists(atPath: script.path) else {
            return "应用内缺少 helper.py"
        }
        let p = Process()
        p.executableURL = Helper.pythonURL
        // -I: ignore the user's Python environment variables and site directory
        p.arguments = ["-I", script.path] + (mock ? ["--mock"] : [])
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"  // never write into the signed bundle
        env["PYTHONIOENCODING"] = "utf-8"
        p.environment = env

        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        let logURL = Helper.runtimeDir.appendingPathComponent("helper.log")
        fm.createFile(atPath: logURL.path, contents: nil)
        p.standardError = (try? FileHandle(forWritingTo: logURL)) ?? FileHandle.nullDevice

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                outPipe.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                self.input = nil
                let waiting = self.callbacks
                self.callbacks = [:]
                waiting.values.forEach { $0(.failure(.message("助手进程已退出"))) }
                self.onExit?()
            }
        }
        do { try p.run() } catch { return "无法启动助手：\(error.localizedDescription)" }
        process = p
        input = inPipe.fileHandleForWriting
        return nil
    }

    func stop() {
        onExit = nil
        write(["cmd": "quit"])
        process?.terminate()
    }

    func send(_ cmd: String, _ params: [String: Any] = [:], completion: Completion? = nil) {
        var obj = params
        obj["cmd"] = cmd
        if let completion = completion {
            let id = nextID
            nextID += 1
            obj["id"] = id
            callbacks[id] = completion
            guard write(obj) else {
                callbacks[id] = nil
                completion(.failure(.message("助手未运行")))
                return
            }
        } else {
            write(obj)
        }
    }

    @discardableResult
    private func write(_ obj: [String: Any]) -> Bool {
        guard let input = input, process?.isRunning == true,
              var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        data.append(0x0A)
        do { try input.write(contentsOf: data) } catch { return false }
        return true
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if let id = obj["id"] as? Int, let cb = callbacks.removeValue(forKey: id) {
                if (obj["ok"] as? Bool) == true {
                    cb(.success(obj["data"] ?? NSNull()))
                } else if (obj["auth"] as? Bool) == false {
                    cb(.failure(.authRequired))
                } else {
                    cb(.failure(.message(obj["error"] as? String ?? "未知错误")))
                }
            } else if obj["event"] != nil {
                onEvent?(obj)
            }
        }
    }
}
