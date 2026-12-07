@preconcurrency import CoreML
import Foundation
import Observation

/// 说话人声纹模型：3D-Speaker 的 CAM++（中文 20 万人训练，7.2M 参数）的 Core ML 版本。
///
/// 模型文件来自 Hugging Face 上的 `FluidInference/campplus-coreml`（固定到某个提交，避免上游悄悄换模型），
/// 第一次开启「区分说话人」时下载约 29 MB，之后完全离线。下载失败时自动改用国内镜像 hf-mirror.com。
@MainActor
@Observable
final class SpeakerModelStore {
    enum State: Equatable {
        case notDownloaded
        /// 已下载到本机，还没加载进内存
        case installed
        case downloading(progress: Double)
        case loading
        case ready
        case failed(String)
    }

    private(set) var state: State

    @ObservationIgnored private var loadTask: Task<CampPlusModels, Error>?

    init() {
        state = CampPlusDownloader.isInstalled ? .installed : .notDownloaded
    }

    var isInstalled: Bool { CampPlusDownloader.isInstalled }

    /// 开始下载 / 加载（重复调用只会执行一次），返回加载好的模型。
    @discardableResult
    func prepare() -> Task<CampPlusModels, Error> {
        if let loadTask { return loadTask }
        let task = Task { [weak self] () throws -> CampPlusModels in
            do {
                if !CampPlusDownloader.isInstalled {
                    self?.state = .downloading(progress: 0)
                    try await CampPlusDownloader.download { progress in
                        Task { @MainActor in
                            if case .downloading = self?.state { self?.state = .downloading(progress: progress) }
                        }
                    }
                }
                self?.state = .loading
                let models = try await Task.detached(priority: .userInitiated) {
                    try CampPlusModels.load(from: CampPlusDownloader.directory)
                }.value
                self?.state = .ready
                return models
            } catch {
                self?.state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                self?.loadTask = nil
                throw error
            }
        }
        loadTask = task
        return task
    }

    func models() async throws -> CampPlusModels {
        try await prepare().value
    }
}

/// 两个 Core ML 模型：波形 → 80 维 fbank，fbank → 192 维声纹向量。
struct CampPlusModels: @unchecked Sendable {
    let preprocessor: MLModel
    let embedder: MLModel

    /// computeUnits 只作用于声纹模型（fbank 预处理始终在 CPU）。App 用默认的 .cpuOnly；
    /// 评测工具可传 .cpuAndNeuralEngine 对比神经引擎（FP16）的声纹一致性、速度和 DER。
    static func load(from directory: URL, computeUnits: MLComputeUnits = .cpuOnly) throws -> CampPlusModels {
        // 只用 CPU：
        // - 锁屏后 App 在后台继续录音，iOS 不允许后台提交 GPU 任务，用 GPU 会出错甚至崩溃；
        // - 这版模型是 FP32，神经引擎只算 FP16，上游说明 FP16 版在部分长度上声纹会错乱。
        //   要上神经引擎得先用评测工具（bench/）对比 FP16 和 FP32 的声纹一致性。
        // 输入已固定为 1.5 秒窗口（见 CampPlusEmbedder），每句最多 3 次推理，7.2M 参数的模型在 CPU 上很省。
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        let embedderConfig = MLModelConfiguration()
        embedderConfig.computeUnits = computeUnits
        return CampPlusModels(
            preprocessor: try MLModel(
                contentsOf: directory.appendingPathComponent("\(CampPlusDownloader.preprocessorName).mlmodelc"),
                configuration: cpu
            ),
            embedder: try MLModel(
                contentsOf: directory.appendingPathComponent("\(CampPlusDownloader.embedderName).mlmodelc"),
                configuration: embedderConfig
            )
        )
    }
}

enum CampPlusDownloader {
    static let repo = "FluidInference/campplus-coreml"
    /// 固定的模型版本（v2：Kaldi Povey fbank + FP32，2026-11 更新）
    static let revision = "b7be41fcf4bf7697d879ca71c687dc532854e8a2"
    static let preprocessorName = "CamPlusPreprocessor_v2"
    static let embedderName = "CamPlusPlus_v2"
    static let hosts = ["huggingface.co", "hf-mirror.com"]

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("SpeakerModels", isDirectory: true)
            .appendingPathComponent("campplus-\(revision.prefix(7))", isDirectory: true)
    }

    private static var completeMarker: URL { directory.appendingPathComponent(".complete") }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: completeMarker.path)
    }

    enum DownloadError: LocalizedError {
        case badResponse(Int)
        case emptyListing

        var errorDescription: String? {
            switch self {
            case .badResponse(let code): "说话人模型下载失败（HTTP \(code)），请检查网络后重试。"
            case .emptyListing: "没有找到说话人模型文件，请稍后重试。"
            }
        }
    }

    private struct Entry: Decodable {
        let type: String
        let path: String
        let size: Int?
    }

    static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        var lastError: Error = DownloadError.emptyListing
        for host in hosts {
            do {
                try await download(from: host, progress: progress)
                return
            } catch {
                if error is CancellationError { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private static func download(from host: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: directory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        // 用 Hugging Face 的目录接口列出 .mlmodelc 里的全部文件
        var files: [Entry] = []
        for folder in [preprocessorName, embedderName] {
            let url = URL(string: "https://\(host)/api/models/\(repo)/tree/\(revision)/\(folder).mlmodelc?recursive=true")!
            let (data, response) = try await URLSession.shared.data(from: url)
            try check(response)
            files += try JSONDecoder().decode([Entry].self, from: data).filter { $0.type == "file" }
        }
        guard !files.isEmpty else { throw DownloadError.emptyListing }

        let total = Double(max(files.reduce(0) { $0 + ($1.size ?? 0) }, 1))
        var finished = 0.0
        for file in files {
            try Task.checkCancellation()
            let remote = URL(string: "https://\(host)/\(repo)/resolve/\(revision)/\(file.path)")!
            let local = directory.appendingPathComponent(file.path)
            try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            let size = Double(file.size ?? 0)
            let done = finished
            try await downloadFile(remote, to: local) { fraction in
                progress(min((done + fraction * size) / total, 1))
            }
            finished += size
            progress(min(finished / total, 1))
        }
        fm.createFile(atPath: completeMarker.path, contents: Data())
    }

    private static func check(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.badResponse(http.statusCode)
        }
    }

    private final class ObservationBox: @unchecked Sendable {
        var observation: NSKeyValueObservation?
    }

    private static func downloadFile(
        _ remote: URL,
        to local: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let box = ObservationBox()
        defer { box.observation?.invalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: remote) { temp, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                do {
                    if let response { try check(response) }
                    guard let temp else { throw DownloadError.badResponse(-1) }
                    try? FileManager.default.removeItem(at: local)
                    try FileManager.default.moveItem(at: temp, to: local)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            box.observation = task.progress.observe(\.fractionCompleted) { p, _ in
                progress(p.fractionCompleted)
            }
            task.resume()
        }
    }
}
