import AVFoundation
import Foundation
import Observation
import Speech

/// 核心管线：麦克风 → SpeechAnalyzer(SpeechTranscriber) → 临时结果 + 确定结果。
///
/// - 临时结果（volatile）：识别过程中不断被覆盖，显示为半透明的“正在说”的一行。
/// - 确定结果（finalized）：不再变化，追加进 `segments`，形成滚动字幕。
@MainActor
@Observable
final class LiveTranscriber {
    enum Phase: Equatable {
        case idle
        case preparing
        case downloadingModel(progress: Double)
        case listening
        case finishing
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .preparing, .downloadingModel, .finishing: true
            default: false
            }
        }
    }

    // MARK: 对界面公开的状态

    private(set) var phase: Phase = .idle
    private(set) var segments: [TranscriptSegment] = []
    private(set) var volatileText: String = ""
    /// 本次录音里的说话人（声纹 + 自动认出的名字）
    private(set) var speakerProfiles: [SpeakerProfile] = []
    /// 每句话的声纹，随记录一起保存
    private(set) var segmentEmbeddings: [SegmentEmbedding] = []
    /// 声纹库快照，开始录音时交给识别管线用于自动认人
    var knownVoices: [KnownVoice] = []
    private(set) var audioLevel: Float = 0
    private(set) var startedAt: Date?
    private(set) var availableLocales: [Locale] = []
    var locale: Locale
    /// 端侧说话人区分的声纹模型（下载状态给设置页显示）
    let speakerModel = SpeakerModelStore()

    var isListening: Bool { phase == .listening }
    var hasContent: Bool { !segments.isEmpty || !volatileText.isEmpty }

    var transcript: Transcript {
        Transcript(
            segments: segments,
            localeIdentifier: locale.identifier,
            startedAt: startedAt ?? .now,
            speakerProfiles: speakerProfiles
        )
    }

    // MARK: 内部

    private let capture = AudioCapture()
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var interruptionTask: Task<Void, Never>?

    // 说话人区分：每确定一句，就把那段音频排进队列，由一个后台任务按顺序算声纹、聚类
    private let speakerAudio = SpeakerAudioBuffer()
    private let diarizer = SpeakerDiarizer()
    private var speakerJobs: AsyncStream<SpeakerJob>.Continuation?
    private var speakerTask: Task<Void, Never>?

    private struct SpeakerJob: Sendable {
        var segmentID: UUID
        var samples: [Float]
    }

    /// 识别引擎：标准（SpeechTranscriber，长语音准确率高）或听写（DictationTranscriber，支持原生热词和远场）
    enum Engine: String, CaseIterable, Identifiable {
        case speech
        case dictation
        var id: String { rawValue }
        var title: String {
            switch self {
            case .speech: "标准"
            case .dictation: "听写（原生热词）"
            }
        }
    }
    static let engineKey = "recognitionEngine"
    var engine: Engine {
        get {
            access(keyPath: \.engine)
            return UserDefaults.standard.string(forKey: Self.engineKey).flatMap(Engine.init(rawValue:)) ?? .speech
        }
        set {
            withMutation(keyPath: \.engine) {
                UserDefaults.standard.set(newValue.rawValue, forKey: Self.engineKey)
            }
        }
    }

    /// 专有名词库（由界面同步进来）；开始录音时和声纹库人名一起生成纠错器
    var vocabulary: [VocabularyTerm] = []
    private var hotwords = HotwordCorrector(terms: [])

    static let diarizationKey = "speakerDiarizationEnabled"
    var diarizationEnabled: Bool {
        get {
            access(keyPath: \.diarizationEnabled)
            return UserDefaults.standard.object(forKey: Self.diarizationKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.diarizationEnabled) {
                UserDefaults.standard.set(newValue, forKey: Self.diarizationKey)
            }
            if newValue { speakerModel.prepare() }
        }
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: "transcriberLocale")
        locale = saved.map(Locale.init(identifier:)) ?? Locale.current
    }

    // MARK: 语言

    func loadLocales() async {
        let supported = await SpeechTranscriber.supportedLocales
        let preferred = ["zh-CN", "zh-TW", "zh-HK", "en-US", "en-GB", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES"]
        availableLocales = supported.sorted { lhs, rhs in
            let l = preferred.firstIndex(of: lhs.identifier(.bcp47)) ?? Int.max
            let r = preferred.firstIndex(of: rhs.identifier(.bcp47)) ?? Int.max
            if l != r { return l < r }
            return Self.displayName(for: lhs) < Self.displayName(for: rhs)
        }
        if let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            locale = match
        }
    }

    func select(_ newLocale: Locale) {
        guard !isListening else { return }
        locale = newLocale
        UserDefaults.standard.set(newLocale.identifier, forKey: "transcriberLocale")
    }

    static func displayName(for locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    // MARK: 开始 / 停止

    func toggle() async {
        if isListening { await stop() } else { await start() }
    }

    func start() async {
        guard !phase.isBusy, !isListening else { return }

        guard await AVAudioApplication.requestRecordPermission() else {
            phase = .failed("需要麦克风权限。请到「设置 › 实时字幕」中打开麦克风。")
            return
        }

        phase = .preparing
        do {
            guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
                throw TranscriberError.unsupportedLocale(Self.displayName(for: locale))
            }

            // 专有名词：词库 + 声纹库里的人名
            let names = knownVoices.map(\.name).filter { !$0.isEmpty }
            hotwords = HotwordCorrector(terms: vocabulary + names.map { VocabularyTerm(text: $0) })

            let module: any SpeechModule
            let results: AsyncThrowingStream<(text: AttributedString, range: CMTimeRange, isFinal: Bool), Error>
            switch engine {
            case .speech:
                let transcriber = SpeechTranscriber(
                    locale: supported,
                    transcriptionOptions: [],
                    reportingOptions: [.volatileResults],
                    attributeOptions: [.audioTimeRange]
                )
                module = transcriber
                results = Self.unify(transcriber.results) { ($0.text, $0.range, $0.isFinal) }
            case .dictation:
                guard let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: supported) else {
                    throw TranscriberError.unsupportedLocale(Self.displayName(for: supported))
                }
                let transcriber = DictationTranscriber(
                    locale: dictationLocale,
                    contentHints: [],
                    transcriptionOptions: [.punctuation],
                    reportingOptions: [.volatileResults],
                    attributeOptions: [.audioTimeRange]
                )
                module = transcriber
                results = Self.unify(transcriber.results) { ($0.text, $0.range, $0.isFinal) }
            }

            try await ensureModelInstalled(for: module)

            let analyzer = SpeechAnalyzer(modules: [module])
            if engine == .dictation, !hotwords.contextualStrings.isEmpty {
                // 只有 DictationTranscriber 会用 contextualStrings（SpeechTranscriber 会忽略）
                let context = AnalysisContext()
                context.contextualStrings[.general] = hotwords.contextualStrings
                try? await analyzer.setContext(context)
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                throw TranscriberError.noAudioFormat
            }

            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            self.analyzer = analyzer
            self.inputContinuation = continuation

            // 新的一次录音：清空上一次的内容
            segments = []
            volatileText = ""
            speakerProfiles = []
            segmentEmbeddings = []

            if diarizationEnabled { startDiarization() }

            resultsTask = Task { [weak self] in
                do {
                    for try await result in results {
                        self?.handle(text: result.text, range: result.range, isFinal: result.isFinal)
                    }
                } catch {
                    self?.fail(error)
                }
            }

            try await analyzer.start(inputSequence: stream)

            try capture.start(
                targetFormat: format,
                speakerAudio: speakerJobs == nil ? nil : speakerAudio,
                onBuffer: { buffer in
                    continuation.yield(AnalyzerInput(buffer: buffer))
                },
                onLevel: { [weak self] level in
                    Task { @MainActor in self?.updateLevel(level) }
                }
            )

            startedAt = .now
            phase = .listening
            observeInterruptions()
        } catch {
            await tearDown()
            fail(error)
        }
    }

    func stop() async {
        guard isListening else { return }
        phase = .finishing
        capture.stop()
        inputContinuation?.finish()
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            await analyzer?.cancelAndFinishNow()
        }
        await resultsTask?.value
        commitVolatileText()
        await finishDiarization()
        await tearDown()
        phase = .idle
    }

    func clear() {
        guard !isListening else { return }
        segments = []
        volatileText = ""
        speakerProfiles = []
        segmentEmbeddings = []
        startedAt = nil
        if case .failed = phase { phase = .idle }
    }

    func dismissError() {
        if case .failed = phase { phase = .idle }
    }

    // MARK: 结果处理

    private func handle(text attributed: AttributedString, range: CMTimeRange, isFinal: Bool) {
        let text = String(attributed.characters)
        if isFinal {
            volatileText = ""
            // 确定的句子按专有名词库纠错（拼音模糊匹配 + 英文大小写）
            let trimmed = hotwords.correct(text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !trimmed.isEmpty else { return }
            let start = range.start.seconds
            let end = range.end.seconds
            let lastEnd = segments.last?.end ?? 0
            let segment = TranscriptSegment(
                text: trimmed,
                start: start.isFinite ? start : lastEnd,
                end: end.isFinite ? end : lastEnd
            )
            segments.append(segment)
            enqueueSpeakerJob(for: segment)
        } else {
            volatileText = text
        }
    }

    /// 停止时如果还有没确定的临时文字，也保留下来，避免丢字。
    private func commitVolatileText() {
        let trimmed = volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
        volatileText = ""
        guard !trimmed.isEmpty else { return }
        let lastEnd = segments.last?.end ?? 0
        let elapsed = startedAt.map { Date.now.timeIntervalSince($0) } ?? lastEnd
        let segment = TranscriptSegment(text: trimmed, start: lastEnd, end: max(lastEnd, elapsed))
        segments.append(segment)
        enqueueSpeakerJob(for: segment)
    }

    // MARK: 说话人区分

    private func startDiarization() {
        speakerAudio.reset()
        let (stream, continuation) = AsyncStream.makeStream(of: SpeakerJob.self)
        speakerJobs = continuation
        let diarizer = self.diarizer
        let modelTask = speakerModel.prepare()
        let library = knownVoices
        speakerTask = Task { [weak self] in
            await diarizer.reset(library: library)
            // 模型还在下载时，句子先排队；下载好后按顺序补上标注
            guard let models = try? await modelTask.value,
                  let embedder = try? CampPlusEmbedder(models: models) else { return }
            for await job in stream {
                if Task.isCancelled { break }
                guard let assignment = await diarizer.assign(samples: job.samples, embedder: embedder) else { continue }
                self?.apply(assignment, to: job.segmentID)
            }
        }
    }

    private func enqueueSpeakerJob(for segment: TranscriptSegment) {
        guard let speakerJobs else { return }
        // 前后各多取 0.15 秒，弥补识别时间戳的轻微偏差
        let samples = speakerAudio.samples(from: max(segment.start - 0.15, 0), to: segment.end + 0.15)
        speakerJobs.yield(SpeakerJob(segmentID: segment.id, samples: samples))
    }

    private func apply(_ assignment: SpeakerDiarizer.Assignment, to segmentID: UUID) {
        var updated = segments
        if !assignment.merged.isEmpty {
            for i in updated.indices {
                if let old = updated[i].speaker, let new = assignment.merged[old] { updated[i].speaker = new }
            }
        }
        if let index = updated.firstIndex(where: { $0.id == segmentID }) {
            updated[index].speaker = assignment.speaker
        }
        if let embedding = assignment.embedding {
            segmentEmbeddings.append(SegmentEmbedding(segmentID: segmentID, vector: embedding))
        }
        speakerProfiles = assignment.profiles
        if updated != segments { segments = updated }
    }

    /// 停止时：模型已就绪就等最后几句算完再收尾；模型还没下载好就不等了。
    private func finishDiarization() async {
        speakerJobs?.finish()
        speakerJobs = nil
        if speakerModel.state == .ready {
            await speakerTask?.value
            await reclusterSpeakers()
        } else {
            speakerTask?.cancel()
        }
        speakerTask = nil
    }

    /// 停止后用全部句子的声纹整体重聚类一次，修正录音中早期分错的说话人（见 SpeakerReclusterer）。
    private func reclusterSpeakers() async {
        let embeddings = Dictionary(segmentEmbeddings.map { ($0.segmentID, $0.floats) }, uniquingKeysWith: { a, _ in a })
        let items = segments.map {
            SpeakerReclusterer.Item(id: $0.id, seconds: $0.end - $0.start, embedding: embeddings[$0.id], speaker: $0.speaker)
        }
        let previous = speakerProfiles
        let library = knownVoices.filter { $0.vector.count == VoiceVector.dimension }
        guard let result = await Task.detached(priority: .userInitiated, operation: {
            SpeakerReclusterer.run(items, previous: previous, library: library)
        }).value else { return }
        var updated = segments
        for i in updated.indices {
            if let label = result.labels[updated[i].id] { updated[i].speaker = label }
        }
        speakerProfiles = result.profiles
        if updated != segments { segments = updated }
    }

    private func updateLevel(_ level: Float) {
        // 平滑一下，让声波动画不抖
        audioLevel = isListening ? audioLevel * 0.5 + level * 0.5 : 0
    }

    private func fail(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        phase = .failed(message)
    }

    /// 锁屏后靠后台音频模式继续转写；但来电、闹钟等会打断麦克风，这时自动停止并保存已有字幕。
    private func observeInterruptions() {
        interruptionTask?.cancel()
        interruptionTask = Task { [weak self] in
            let notifications = NotificationCenter.default.notifications(named: AVAudioSession.interruptionNotification)
            for await note in notifications {
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .began else { continue }
                await self?.stop()
                break
            }
        }
    }

    private func tearDown() async {
        interruptionTask?.cancel()
        interruptionTask = nil
        capture.stop()
        inputContinuation?.finish()
        inputContinuation = nil
        speakerJobs?.finish()
        speakerJobs = nil
        speakerTask?.cancel()
        speakerTask = nil
        resultsTask = nil
        analyzer = nil
        audioLevel = 0
    }

    /// 两种识别模块的结果类型不同，统一成 (文字, 时间区间, 是否确定)
    private static func unify<S: AsyncSequence & Sendable>(
        _ sequence: S,
        _ transform: @escaping @Sendable (S.Element) -> (text: AttributedString, range: CMTimeRange, isFinal: Bool)
    ) -> AsyncThrowingStream<(text: AttributedString, range: CMTimeRange, isFinal: Bool), Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in sequence { continuation.yield(transform(element)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: 模型下载

    /// 本机模型由系统管理；第一次使用某种语言时需要下载，之后完全离线。
    private func ensureModelInstalled(for module: any SpeechModule) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
            return // 已安装
        }
        phase = .downloadingModel(progress: 0)
        let progress = request.progress
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                self?.phase = .downloadingModel(progress: progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { watcher.cancel() }
        try await request.downloadAndInstall()
        phase = .preparing
    }
}

enum TranscriberError: LocalizedError {
    case unsupportedLocale(String)
    case noAudioFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedLocale(let name): "本机转写暂不支持「\(name)」，请换一种语言。"
        case .noAudioFormat: "无法获取语音模型需要的音频格式。"
        }
    }
}
