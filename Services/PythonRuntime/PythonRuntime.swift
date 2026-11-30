import CryptoKit
import Foundation
import Observation

/// A Python environment ModelForge installs on demand. Each engine has its own
/// virtual environment and pinned, hash-locked dependencies.
nonisolated enum EngineKind: String, CaseIterable, Identifiable, Sendable {
    /// PyTorch + diffusers on the Apple GPU (MPS): broad image-model support.
    case diffusers
    // TODO(Milestone 5–7): mlx (mflux), audio, video engines.

    var id: String { rawValue }

    var title: String {
        switch self {
        case .diffusers: return "Image & music engine (PyTorch)"
        }
    }

    var lockFileName: String { "requirements-\(rawValue).lock" }

    /// Shown before installing.
    var approximateDownload: String {
        switch self {
        case .diffusers: return "about 650 MB"
        }
    }
}

/// Where everything lives. Nothing is written outside this folder, and the
/// user's own Python installations are never used or modified.
nonisolated struct RuntimeLayout: Sendable {
    let root: URL

    static var standard: RuntimeLayout {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return RuntimeLayout(root: base.appendingPathComponent("ModelForge/Runtime", isDirectory: true))
    }

    var binDirectory: URL { root.appendingPathComponent("bin", isDirectory: true) }
    var uv: URL { binDirectory.appendingPathComponent("uv") }
    var pythonInstalls: URL { root.appendingPathComponent("python", isDirectory: true) }
    var uvCache: URL { root.appendingPathComponent("cache", isDirectory: true) }
    var logs: URL { root.deletingLastPathComponent().appendingPathComponent("Logs", isDirectory: true) }

    func environmentFolder(_ engine: EngineKind) -> URL {
        root.appendingPathComponent("envs/\(engine.rawValue)", isDirectory: true)
    }

    func python(_ engine: EngineKind) -> URL {
        environmentFolder(engine).appendingPathComponent("bin/python")
    }

    func marker(_ engine: EngineKind) -> URL {
        environmentFolder(engine).appendingPathComponent(".modelforge-install.json")
    }
}

/// Installs and verifies the Python runtime with `uv`.
///
/// Steps: download a pinned, checksum-verified `uv` → `uv python install`
/// (a standalone CPython, downloaded and verified by uv) → `uv venv` →
/// `uv pip install --require-hashes` from the bundled lockfile → import check.
/// An install is valid only while its lockfile hash matches the bundled one,
/// so app updates that change dependencies trigger a reinstall.
@Observable
final class PythonRuntime {
    enum Step: Int, CaseIterable, Sendable {
        case downloadingUV, installingPython, creatingEnvironment, installingPackages, verifying

        var title: String {
            switch self {
            case .downloadingUV: return "Downloading the installer"
            case .installingPython: return "Installing Python"
            case .creatingEnvironment: return "Creating an isolated environment"
            case .installingPackages: return "Installing PyTorch, diffusers and transformers"
            case .verifying: return "Checking the Apple GPU"
            }
        }
    }

    enum Status: Equatable {
        case notInstalled
        case outdated
        case installing(step: Step, detail: String)
        case ready
        case failed(String)

        var isReady: Bool { self == .ready }
        var isInstalling: Bool { if case .installing = self { return true } else { return false } }
    }

    // Pinned installer. Update all three together.
    static let uvVersion = "0.13.10"
    static let uvURL = URL(string: "https://github.com/astral-sh/uv/releases/download/0.13.10/uv-aarch64-apple-darwin.tar.gz")!
    static let uvSHA256 = "e419bf07533bdbf48795fc793601c834dd79db57a8c49ce8e25cfe3a8639958d"
    static let pythonVersion = "3.12"

    private(set) var status: [EngineKind: Status] = [:]
    /// Recent installer output, for the "Show details" disclosure.
    private(set) var log: [String] = []

    @ObservationIgnored let layout: RuntimeLayout
    @ObservationIgnored let resources: URL
    @ObservationIgnored private var installTasks: [EngineKind: Task<Void, Never>] = [:]

    init(layout: RuntimeLayout = .standard, resources: URL = Bundle.main.resourceURL!) {
        self.layout = layout
        self.resources = resources
        for engine in EngineKind.allCases { refresh(engine) }
    }

    func status(of engine: EngineKind) -> Status { status[engine] ?? .notInstalled }

    var workerScript: URL { resources.appendingPathComponent("modelforge_worker.py") }

    func lockFile(_ engine: EngineKind) -> URL { resources.appendingPathComponent(engine.lockFileName) }

    /// Re-reads install state from disk.
    func refresh(_ engine: EngineKind) {
        if status(of: engine).isInstalling { return }
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: layout.python(engine).path),
              let data = try? Data(contentsOf: layout.marker(engine)),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data)
        else {
            status[engine] = .notInstalled
            return
        }
        status[engine] = marker.lockSHA256 == lockHash(engine) ? .ready : .outdated
    }

    // MARK: Environment

    /// A minimal, predictable environment for every subprocess. Nothing is
    /// inherited from the user's shell (no PYTHONPATH, conda or pyenv settings).
    func environment() -> [String: String] {
        var env: [String: String] = [
            "PATH": "\(layout.binDirectory.path):/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
            "UV_PYTHON_INSTALL_DIR": layout.pythonInstalls.path,
            "UV_CACHE_DIR": layout.uvCache.path,
            "UV_PYTHON_PREFERENCE": "only-managed",
            "UV_NO_CONFIG": "1",
            "UV_NO_MODIFY_PATH": "1",
            "PYTHONNOUSERSITE": "1",
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONUNBUFFERED": "1",
            // Local generation never contacts Hugging Face; models are already on disk.
            "HF_HUB_OFFLINE": "1",
            "HF_HUB_DISABLE_TELEMETRY": "1",
            "DO_NOT_TRACK": "1",
            "TOKENIZERS_PARALLELISM": "false",
            // Run the few operators MPS lacks on the CPU instead of failing.
            "PYTORCH_ENABLE_MPS_FALLBACK": "1",
            // Every torch.load in the engine is weights-only, even when a library asks for
            // weights_only=False: a malicious .ckpt/.bin/.pt can't run code (spec §7).
            // Verified: without this, a crafted pickle ran its payload before failing.
            "TORCH_FORCE_WEIGHTS_ONLY_LOAD": "1",
            "TRANSFORMERS_OFFLINE": "1",
        ]
        if let user = ProcessInfo.processInfo.environment["USER"] { env["USER"] = user }
        return env
    }

    // MARK: Install / remove

    func install(_ engine: EngineKind) {
        guard installTasks[engine] == nil else { return }
        log = []
        installTasks[engine] = Task { [weak self] in
            guard let self else { return }
            defer { self.installTasks[engine] = nil }
            do {
                try await self.performInstall(engine)
                self.status[engine] = .ready
                self.append("Done.")
            } catch is CancellationError {
                self.status[engine] = .notInstalled
            } catch {
                self.status[engine] = .failed(Self.friendly(error))
                self.append("Error: \(error.localizedDescription)")
            }
        }
    }

    func cancelInstall(_ engine: EngineKind) {
        installTasks[engine]?.cancel()
    }

    /// Deletes the engine's environment (the shared Python and uv stay).
    func remove(_ engine: EngineKind) throws {
        cancelInstall(engine)
        let folder = layout.environmentFolder(engine)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        refresh(engine)
    }

    /// Deletes everything ModelForge installed (uv, Python, environments, cache).
    func removeAll() throws {
        EngineKind.allCases.forEach(cancelInstall)
        if FileManager.default.fileExists(atPath: layout.root.path) {
            try FileManager.default.removeItem(at: layout.root)
        }
        EngineKind.allCases.forEach(refresh)
    }

    private func performInstall(_ engine: EngineKind) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: layout.binDirectory, withIntermediateDirectories: true)
        let env = environment()

        set(engine, .downloadingUV, "uv \(Self.uvVersion)")
        try await ensureUV()

        set(engine, .installingPython, "Python \(Self.pythonVersion)")
        try await runUV(["python", "install", Self.pythonVersion], env: env)

        set(engine, .creatingEnvironment, "")
        let folder = layout.environmentFolder(engine)
        if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
        try await runUV(["venv", folder.path, "--python", Self.pythonVersion, "--no-project"], env: env)

        let packageCount = (try? String(contentsOf: lockFile(engine), encoding: .utf8))?
            .split(separator: "\n").filter { $0.contains("==") && !$0.hasPrefix(" ") }.count ?? 0
        set(engine, .installingPackages, "\(packageCount) packages")
        try await runUV(["pip", "install", "--python", layout.python(engine).path,
                         "--require-hashes", "--no-deps", "-r", lockFile(engine).path], env: env)

        set(engine, .verifying, "")
        let check = "import json, torch, diffusers; print(json.dumps({'torch': torch.__version__, 'diffusers': diffusers.__version__, 'mps': torch.backends.mps.is_available()}))"
        let output = try await ProcessRunner.run(layout.python(engine), arguments: ["-s", "-c", check], environment: env) { [weak self] line in
            Task { @MainActor in self?.append(line) }
        }
        guard let line = output.last(where: { $0.hasPrefix("{") }),
              let info = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else { throw InstallError.verificationFailed("The engine didn\u{2019}t start correctly.") }
        guard info["mps"] as? Bool == true else {
            throw InstallError.verificationFailed("PyTorch can\u{2019}t use this Mac\u{2019}s GPU (MPS unavailable).")
        }

        let marker = InstallMarker(lockSHA256: lockHash(engine), uvVersion: Self.uvVersion,
                                   torch: info["torch"] as? String, installedAt: .now)
        try JSONEncoder().encode(marker).write(to: layout.marker(engine))
    }

    /// Downloads uv unless the pinned version is already present.
    private func ensureUV() async throws {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: layout.uv.path),
           let output = try? await ProcessRunner.run(layout.uv, arguments: ["--version"], environment: environment()),
           output.joined().contains(Self.uvVersion) {
            append("uv \(Self.uvVersion) already installed")
            return
        }
        append("Downloading \(Self.uvURL.absoluteString)")
        let (downloaded, response) = try await URLSession.shared.download(from: Self.uvURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw InstallError.download("HTTP error") }
        let digest = try Self.sha256(of: downloaded)
        guard digest == Self.uvSHA256 else {
            try? fm.removeItem(at: downloaded)
            throw InstallError.download("The installer\u{2019}s checksum didn\u{2019}t match. It may have been tampered with or corrupted.")
        }
        append("Checksum verified (\(digest.prefix(12))…)")

        let staging = fm.temporaryDirectory.appendingPathComponent("modelforge-uv-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/tar"),
                                    arguments: ["-xzf", downloaded.path, "-C", staging.path],
                                    environment: ["PATH": "/usr/bin:/bin"])
        try? fm.removeItem(at: downloaded)
        let extracted = staging.appendingPathComponent("uv-aarch64-apple-darwin/uv")
        guard fm.fileExists(atPath: extracted.path) else { throw InstallError.download("uv wasn\u{2019}t found in the archive.") }
        if fm.fileExists(atPath: layout.uv.path) { try fm.removeItem(at: layout.uv) }
        try fm.moveItem(at: extracted, to: layout.uv)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: layout.uv.path)
    }

    private func runUV(_ arguments: [String], env: [String: String]) async throws {
        append("$ uv \(arguments.joined(separator: " "))")
        try await ProcessRunner.run(layout.uv, arguments: arguments, environment: env) { [weak self] line in
            Task { @MainActor in self?.append(line) }
        }
    }

    // MARK: Helpers

    struct InstallMarker: Codable {
        var lockSHA256: String
        var uvVersion: String
        var torch: String?
        var installedAt: Date
    }

    enum InstallError: LocalizedError {
        case download(String)
        case verificationFailed(String)

        var errorDescription: String? {
            switch self {
            case .download(let message): return "Couldn\u{2019}t download the installer: \(message)"
            case .verificationFailed(let message): return message
            }
        }
    }

    private func set(_ engine: EngineKind, _ step: Step, _ detail: String) {
        status[engine] = .installing(step: step, detail: detail)
        append("\u{2192} \(step.title)")
    }

    private func append(_ line: String) {
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    private func lockHash(_ engine: EngineKind) -> String {
        guard let data = try? Data(contentsOf: lockFile(engine)) else { return "missing" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func friendly(_ error: Error) -> String {
        if let urlError = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .timedOut].contains(urlError.code) {
            return "You appear to be offline. Setup needs an internet connection once; after that, generation works offline."
        }
        if let failure = error as? ProcessRunner.Failure {
            let tail = failure.outputTail.suffix(3).joined(separator: " ")
            if tail.localizedCaseInsensitiveContains("No space left") {
                return "There isn\u{2019}t enough free disk space to finish setup."
            }
            return "Setup failed while running \(failure.command). \(tail)"
        }
        return error.localizedDescription
    }
}
