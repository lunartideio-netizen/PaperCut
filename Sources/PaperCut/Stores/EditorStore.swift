import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Observation
import PaperCutCore
import SwiftUI
import UniformTypeIdentifiers

/// 60Hz 播放头独立可观察时钟：将高频时间跳动严格隔离在极小叶子视图内，避免触发大面板 / Canvas 重绘
@MainActor
@Observable
public final class PlayheadClock {
    public var currentTime: Double = 0
    /// 3Hz 量化桶（仅用于底部放大波形轴的播放跟随滚动）
    public var scrollBucket3Hz: Int = 0

    public init() {}

    public func update(_ seconds: Double) {
        currentTime = seconds
        let bucket = Int(seconds * 3.0)
        if scrollBucket3Hz != bucket {
            scrollBucket3Hz = bucket
        }
    }
}

@MainActor
@Observable
public final class EditorStore {
    // MARK: - 独立 60Hz 播放头时钟
    public let playhead = PlayheadClock()

    /// 便捷读写代理（不直接挂载在 EditorStore 存储属性上，避免 60Hz 刷新污染 EditorStore 观察者）
    public var currentTime: Double {
        get { playhead.currentTime }
        set { playhead.update(newValue) }
    }

    // MARK: - 外观与布局状态（A + C 融合）
    public var appearanceMode: ThemeAppearanceMode = .light {
        didSet {
            if !isInitializing {
                UserDefaults.standard.set(appearanceMode.rawValue, forKey: "PaperCut.appearanceMode")
            }
        }
    }
    public var isWaveformDrawerExpanded: Bool = false
    public var waveformZoom: Double = 1.0
    public var autoScrollTranscript: Bool = true
    public var isFindReplaceVisible: Bool = false
    public var findQuery: String = ""
    public var replaceQuery: String = ""
    public var replaceFeedback: String?

    // MARK: - 三档语音引擎选择、外置目录授权与下载状态
    public var selectedEngine: SpeechEngineKind = .senseVoice {
        didSet {
            if !isInitializing {
                UserDefaults.standard.set(selectedEngine.rawValue, forKey: "PaperCut.selectedEngine")
            }
        }
    }
    /// 当前已加载逐字稿由哪个引擎生成（若切换了新引擎且新引擎就绪，设置页支持一键重转写）
    public private(set) var transcribedEngineOfCurrentMedia: SpeechEngineKind?
    public var modelState: ModelAvailabilityState = .checking
    public var activeError: PaperCutUserError?
    public var showTechnicalErrorDetail: Bool = false

    // MARK: - 缓存的环境路径与就绪状态（杜绝 SwiftUI body 同步磁盘 I/O）
    public private(set) var resolvedProjectsRootDirectory: URL = ProjectPersistenceService.resolveProjectsRootDirectory(customOverride: nil)
    public private(set) var resolvedExternalModelsDirectory: URL?
    public private(set) var resolvedJianyingDraftRoot: URL?
    public private(set) var engineReadiness: [SpeechEngineKind: Bool] = [:]
    public private(set) var recentProjectMediaAvailable: [String: Bool] = [:]
    public var autoSaveErrorMessage: String?

    // MARK: - 工程自动保存与首页最近列表
    public private(set) var recentProjects: [SavedProjectSummary] = []
    public var customProjectsRoot: URL? {
        didSet {
            guard !isInitializing else { return }
            if let path = customProjectsRoot?.standardizedFileURL.path {
                UserDefaults.standard.set(path, forKey: ProjectPersistenceService.customRootDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ProjectPersistenceService.customRootDefaultsKey)
            }
            resolvedProjectsRootDirectory = ProjectPersistenceService.resolveProjectsRootDirectory(customOverride: customProjectsRoot)
            refreshRecentProjects()
        }
    }

    // MARK: - 媒体、逐字稿、静音与 NG/口癖设置
    public private(set) var metadata: MediaMetadata?
    public private(set) var pendingImportFilename: String?
    public private(set) var extractedWAVURL: URL?
    public private(set) var waveform: WaveformEnvelope?
    public private(set) var words: [TranscriptWord] = []
    public private(set) var silences: [SilenceGap] = []

    public var silenceSettings = SilenceSettings()
    public var autoCleanSettings = AutoCleanSettings() {
        didSet {
            guard !isInitializing, !isRestoringSnapshot else { return }
            if let encoded = try? JSONEncoder().encode(autoCleanSettings) {
                UserDefaults.standard.set(encoded, forKey: "PaperCut.autoCleanSettings")
            }
        }
    }
    public var subtitleSettings = SubtitleSettings() {
        didSet {
            guard !isInitializing, !isRestoringSnapshot else { return }
            if subtitleSettings != oldValue {
                rebuildSubtitleCacheOnly()
                scheduleDebouncedAutoSave()
            }
        }
    }

    // MARK: - 缓存的派生时间轴数据（仅编辑时更新一次，60Hz 播放完全 O(1) 读取）
    public private(set) var cutRanges: [TimeIntervalRange] = []
    public private(set) var keepRanges: [TimeIntervalRange] = []
    public private(set) var paragraphs: [ManuscriptParagraph] = []
    public private(set) var subtitleCues: [SubtitleCue] = []
    public private(set) var roughCutDuration: Double = 0
    public private(set) var savedPercentage: Int = 0
    public private(set) var activeCutSilenceCount: Int = 0
    public private(set) var deletedWordCount: Int = 0
    public private(set) var totalRetakeTagCount: Int = 0
    public private(set) var totalFillerTagCount: Int = 0
    public private(set) var activeRetakeCutCount: Int = 0
    public private(set) var activeFillerCutCount: Int = 0
    public private(set) var autoCutReviewRanges: [TimeIntervalRange] = []
    public var reviewJumpCursor: Int = 0

    /// 60Hz 二分查找去重输出：仅在跨词/跨段瞬间变更
    public private(set) var activePlayingWordID: UUID?
    public private(set) var activePlayingParagraphID: String?
    public private(set) var activeSubtitlePreviewText: String?

    @ObservationIgnored private var cachedActiveSortedWords: [TranscriptWord] = []
    @ObservationIgnored private var wordToParagraphID: [UUID: String] = [:]
    @ObservationIgnored private var wordIndexByID: [UUID: Int] = [:]

    // MARK: - 选择、连续拖选与多词合并改字状态
    public var selectedWordIDs: Set<UUID> = [] {
        didSet {
            updateSelectedWordsHaveUndeleted()
        }
    }
    public private(set) var selectedWordsHaveUndeleted: Bool = false
    public var lastClickedWordID: UUID?
    public var dragSelectionAnchorID: UUID?
    /// 原地改字气泡挂载的锚点词 ID（支持单选改字与多选连续词合并改字）
    public var editingWordID: UUID?
    public private(set) var editingTargetWordIDs: [UUID] = []
    public var editingWordDraft: String = ""

    // MARK: - 撤销 / 重做栈（@ObservationIgnored 避免数组拷贝开销，覆盖全部编辑状态含字幕排版）
    private struct UndoSnapshot {
        let words: [TranscriptWord]
        let silences: [SilenceGap]
        let silenceSettings: SilenceSettings
        let autoCleanSettings: AutoCleanSettings
        let subtitleSettings: SubtitleSettings
    }
    @ObservationIgnored private var undoStack: [UndoSnapshot] = []
    @ObservationIgnored private var redoStack: [UndoSnapshot] = []
    @ObservationIgnored private var pendingGestureSnapshot: UndoSnapshot?
    @ObservationIgnored private var interactiveSessionDidMutate: Bool = false

    public private(set) var canUndo: Bool = false
    public private(set) var canRedo: Bool = false

    public var canRetranscribeWithSelectedEngine: Bool {
        guard metadata != nil, !isProcessingMedia, modelState.isReady else { return false }
        return transcribedEngineOfCurrentMedia != selectedEngine || words.isEmpty
    }

    // MARK: - 播放器与预览跳过状态
    public let player = AVPlayer()
    public var isPlaying: Bool = false
    public var playbackRate: Float = 1.0
    public var skipCutsInPreview: Bool = true

    // MARK: - 处理与导出进度
    public var isProcessingMedia: Bool = false
    public var processingStatusText: String = ""
    public var processingProgress: Double = 0

    public var isExporting: Bool = false
    public var exportProgress: Double = 0
    public var customExportDirectory: URL? {
        didSet {
            guard !isInitializing else { return }
            if let path = customExportDirectory?.path {
                UserDefaults.standard.set(path, forKey: "PaperCut.lastSaveExportDirectory")
            }
        }
    }
    public var lastExportArtifacts: ExportArtifacts?

    // MARK: - 一键直达剪映状态
    public var isImportingToJianying: Bool = false
    public var customJianyingDraftRoot: URL? {
        didSet {
            guard !isInitializing else { return }
            if let path = customJianyingDraftRoot?.path {
                UserDefaults.standard.set(path, forKey: "PaperCut.customJianyingDraftRoot")
            } else {
                UserDefaults.standard.removeObject(forKey: "PaperCut.customJianyingDraftRoot")
            }
            resolvedJianyingDraftRoot = JianyingDraftExporter.detectDraftRootDirectory(customOverride: customJianyingDraftRoot)
        }
    }
    public var lastJianyingDraft: JianyingDraftArtifacts?

    // MARK: - 私有任务、请求代数与观察者
    private let injectedTranscriberOverride: (any TranscriberProtocol)?
    @ObservationIgnored private var isInitializing: Bool = true
    @ObservationIgnored private var isRestoringSnapshot: Bool = false
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var modelStatusTask: Task<Void, Never>?
    @ObservationIgnored private var modelStatusRequestID: UInt64 = 0
    @ObservationIgnored private var modelDownloadTask: Task<Void, Never>?
    @ObservationIgnored private var activeImportTask: Task<Void, Never>?
    @ObservationIgnored private var importRequestID: UInt64 = 0
    @ObservationIgnored private var activeExportTask: Task<Void, Never>?
    @ObservationIgnored private var activeJianyingTask: Task<Void, Never>?
    @ObservationIgnored private var autoSaveDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var autoSaveWriteTask: Task<Void, Never>?
    @ObservationIgnored private var isPerformingAutoSkipSeek: Bool = false

    public init(transcriberOverride: (any TranscriberProtocol)? = nil) {
        self.injectedTranscriberOverride = transcriberOverride

        if let saved = UserDefaults.standard.string(forKey: "PaperCut.appearanceMode"),
           let mode = ThemeAppearanceMode(rawValue: saved) {
            self.appearanceMode = mode
        }

        if let savedCleanData = UserDefaults.standard.data(forKey: "PaperCut.autoCleanSettings"),
           let decodedClean = try? JSONDecoder().decode(AutoCleanSettings.self, from: savedCleanData) {
            self.autoCleanSettings = decodedClean
        }

        if let savedEngineRaw = UserDefaults.standard.string(forKey: "PaperCut.selectedEngine"),
           let savedEngine = SpeechEngineKind(rawValue: savedEngineRaw) {
            if !savedEngine.requiresExternalStorage || ExternalModelManager.isEngineReady(savedEngine) {
                self.selectedEngine = savedEngine
            } else {
                self.selectedEngine = ExternalModelManager.preferredDefaultEngine()
            }
        } else {
            self.selectedEngine = ExternalModelManager.preferredDefaultEngine()
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if let savedExportPath = UserDefaults.standard.string(forKey: "PaperCut.lastSaveExportDirectory"),
           fm.fileExists(atPath: savedExportPath, isDirectory: &isDir),
           isDir.boolValue {
            self.customExportDirectory = URL(fileURLWithPath: savedExportPath, isDirectory: true)
        }
        if let savedDraftRoot = UserDefaults.standard.string(forKey: "PaperCut.customJianyingDraftRoot"),
           fm.fileExists(atPath: savedDraftRoot, isDirectory: &isDir),
           isDir.boolValue {
            self.customJianyingDraftRoot = URL(fileURLWithPath: savedDraftRoot, isDirectory: true)
        }
        if let savedProjRoot = UserDefaults.standard.string(forKey: ProjectPersistenceService.customRootDefaultsKey),
           !savedProjRoot.isEmpty {
            self.customProjectsRoot = URL(fileURLWithPath: savedProjRoot, isDirectory: true)
        }

        self.isInitializing = false
        refreshEnvironmentCaches()
        refreshRecentProjects()
        setupPlayerTimeObserver()
    }

    isolated deinit {
        teardown()
    }

    public func teardown() {
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = nil
        flushAutoSaveNow(synchronous: true)
        autoSaveWriteTask?.cancel()
        autoSaveWriteTask = nil
        modelStatusTask?.cancel()
        modelStatusTask = nil
        modelDownloadTask?.cancel()
        modelDownloadTask = nil
        activeImportTask?.cancel()
        activeImportTask = nil
        activeExportTask?.cancel()
        activeExportTask = nil
        activeJianyingTask?.cancel()
        activeJianyingTask = nil
        player.pause()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
        if let wav = extractedWAVURL {
            AudioWaveformExtractor.cleanupSessionDirectory(containing: wav)
            extractedWAVURL = nil
        }
    }

    private func currentTranscriber() -> any TranscriberProtocol {
        if let injectedTranscriberOverride {
            return injectedTranscriberOverride
        }
        return SpeechTranscriberFactory.make(for: selectedEngine)
    }

    /// 刷新路径与模型就绪缓存（集中于初始化、用户改路径、打开设置窗口时调用，避免 body 同步磁盘 I/O）
    public func refreshEnvironmentCaches() {
        resolvedProjectsRootDirectory = ProjectPersistenceService.resolveProjectsRootDirectory(customOverride: customProjectsRoot)
        resolvedExternalModelsDirectory = ExternalModelManager.authorizedModelsRootDirectory()
        resolvedJianyingDraftRoot = JianyingDraftExporter.detectDraftRootDirectory(customOverride: customJianyingDraftRoot)

        var readiness: [SpeechEngineKind: Bool] = [:]
        for kind in SpeechEngineKind.allCases {
            readiness[kind] = !kind.requiresExternalStorage || ExternalModelManager.isEngineReady(kind)
        }
        engineReadiness = readiness
        refreshRecentProjectAvailability()
    }

    private func refreshRecentProjectAvailability() {
        let fm = FileManager.default
        var map: [String: Bool] = [:]
        map.reserveCapacity(recentProjects.count)
        for item in recentProjects {
            map[item.id] = fm.fileExists(atPath: item.mediaPath)
        }
        recentProjectMediaAvailable = map
    }

    // MARK: - 派生缓存重算与 O(log N) 播放头同步

    private func rebuildWordIndexMap() {
        var idxMap: [UUID: Int] = [:]
        idxMap.reserveCapacity(words.count)
        for (idx, word) in words.enumerated() {
            idxMap[word.id] = idx
        }
        wordIndexByID = idxMap
        updateSelectedWordsHaveUndeleted()
    }

    private func updateSelectedWordsHaveUndeleted() {
        guard !selectedWordIDs.isEmpty else {
            if selectedWordsHaveUndeleted { selectedWordsHaveUndeleted = false }
            return
        }
        var found = false
        for id in selectedWordIDs {
            if let idx = wordIndexByID[id], idx < words.count, !words[idx].isDeleted {
                found = true
                break
            }
        }
        if selectedWordsHaveUndeleted != found {
            selectedWordsHaveUndeleted = found
        }
    }

    private func syncUndoFlags() {
        let nextUndo = !undoStack.isEmpty
        let nextRedo = !redoStack.isEmpty
        if canUndo != nextUndo { canUndo = nextUndo }
        if canRedo != nextRedo { canRedo = nextRedo }
    }

    /// 拖拽滑块 / 静音边界期间的轻量热路径：仅重算 cutRanges / keepRanges 与时长统计，免除段落与字幕全量重建
    private func rebuildSilenceAndCutCachesOnly() {
        guard let duration = metadata?.duration, duration > 0 else { return }
        let cuts = TimelineSplicer.computeCutRanges(
            totalDuration: duration,
            words: words,
            silences: silences,
            wordCutPaddingMs: autoCleanSettings.wordCutPaddingMs
        )
        let keeps = TimelineSplicer.computeKeepRanges(
            totalDuration: duration,
            cutRanges: cuts,
            protectedWords: words
        )
        let keptDur = TimelineSplicer.totalKeptDuration(keeps)
        cutRanges = cuts
        keepRanges = keeps
        roughCutDuration = keptDur
        if duration > 0.1 {
            let ratio = max(0, min(1, 1.0 - (keptDur / duration)))
            savedPercentage = Int((ratio * 100.0).rounded())
        } else {
            savedPercentage = 0
        }
        activeCutSilenceCount = silences.reduce(0) { $0 + ($1.isCut ? 1 : 0) }
    }

    private func rebuildTimelineAndSubtitleCaches() {
        rebuildWordIndexMap()

        guard let duration = metadata?.duration, duration > 0 else {
            cutRanges = []
            keepRanges = []
            paragraphs = []
            subtitleCues = []
            roughCutDuration = 0
            savedPercentage = 0
            activeCutSilenceCount = 0
            deletedWordCount = 0
            totalRetakeTagCount = 0
            totalFillerTagCount = 0
            activeRetakeCutCount = 0
            activeFillerCutCount = 0
            autoCutReviewRanges = []
            cachedActiveSortedWords = []
            wordToParagraphID = [:]
            syncPlayheadHighlights(at: currentTime)
            return
        }

        let cuts = TimelineSplicer.computeCutRanges(
            totalDuration: duration,
            words: words,
            silences: silences,
            wordCutPaddingMs: autoCleanSettings.wordCutPaddingMs
        )
        let keeps = TimelineSplicer.computeKeepRanges(
            totalDuration: duration,
            cutRanges: cuts,
            protectedWords: words
        )
        let keptDur = TimelineSplicer.totalKeptDuration(keeps)

        cutRanges = cuts
        keepRanges = keeps
        roughCutDuration = keptDur
        if duration > 0.1 {
            let ratio = max(0, min(1, 1.0 - (keptDur / duration)))
            savedPercentage = Int((ratio * 100.0).rounded())
        } else {
            savedPercentage = 0
        }

        activeCutSilenceCount = silences.reduce(0) { $0 + ($1.isCut ? 1 : 0) }
        deletedWordCount = words.reduce(0) { $0 + ($1.isDeleted ? 1 : 0) }
        totalRetakeTagCount = words.reduce(0) { $0 + ($1.deletionReason == .retakeNG ? 1 : 0) }
        totalFillerTagCount = words.reduce(0) { $0 + ($1.deletionReason == .filler ? 1 : 0) }
        activeRetakeCutCount = words.reduce(0) { $0 + (($1.isDeleted && $1.deletionReason == .retakeNG) ? 1 : 0) }
        activeFillerCutCount = words.reduce(0) { $0 + (($1.isDeleted && $1.deletionReason == .filler) ? 1 : 0) }
        autoCutReviewRanges = FillerAndRetakeDetector.reviewJumpRanges(in: words)

        cachedActiveSortedWords = words.filter { !$0.isDeleted }.sorted { $0.start < $1.start }

        let builtParagraphs = TimelineSplicer.buildManuscriptParagraphs(words: words, silences: silences)
        paragraphs = builtParagraphs

        var mapping: [UUID: String] = [:]
        mapping.reserveCapacity(words.count)
        for para in builtParagraphs {
            for tok in para.tokens {
                if case .word(let w) = tok {
                    mapping[w.id] = para.id
                }
            }
        }
        wordToParagraphID = mapping

        subtitleCues = SubtitleFormatter.buildCues(words: words, keepRanges: keeps, settings: subtitleSettings)
        syncPlayheadHighlights(at: currentTime)
    }

    private func rebuildSubtitleCacheOnly() {
        subtitleCues = SubtitleFormatter.buildCues(words: words, keepRanges: keepRanges, settings: subtitleSettings)
        syncPlayheadHighlights(at: currentTime)
    }

    private func syncPlayheadHighlights(at time: Double) {
        let nextWordID = TimelineSplicer.findActiveWordID(at: time, in: cachedActiveSortedWords)
        if nextWordID != activePlayingWordID {
            activePlayingWordID = nextWordID
            let nextParaID = nextWordID.flatMap { wordToParagraphID[$0] }
            if nextParaID != activePlayingParagraphID {
                activePlayingParagraphID = nextParaID
            }
        }
        let nextSub = TimelineSplicer.findActiveSubtitleText(at: time, in: subtitleCues)
        if nextSub != activeSubtitlePreviewText {
            activeSubtitlePreviewText = nextSub
        }
    }

    // MARK: - 0. 集中式无感自动保存与最近工程恢复

    public func refreshRecentProjects() {
        recentProjects = ProjectPersistenceService.listRecentProjects(rootDirectory: customProjectsRoot)
        refreshRecentProjectAvailability()
    }

    public func scheduleDebouncedAutoSave() {
        guard metadata != nil, waveform != nil, !isProcessingMedia else { return }
        autoSaveDebounceTask?.cancel()
        autoSaveDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.flushAutoSaveNow(synchronous: false)
        }
    }

    public func flushAutoSaveNow(synchronous: Bool = false) {
        guard let metadata, let waveform, !isProcessingMedia else { return }
        guard !words.isEmpty || !silences.isEmpty else { return }
        guard let identity = ProjectPersistenceService.mediaIdentity(for: metadata.url) else { return }

        let snapshot = ProjectSnapshot(
            id: identity.id,
            mediaPath: metadata.url.standardizedFileURL.path,
            mediaFileSize: identity.size,
            mediaModifiedTimestamp: identity.modifiedTimestamp,
            metadata: metadata,
            waveform: waveform,
            words: words,
            silences: silences,
            silenceSettings: silenceSettings,
            subtitleSettings: subtitleSettings,
            autoCleanSettings: autoCleanSettings,
            engineKind: transcribedEngineOfCurrentMedia ?? selectedEngine,
            lastPlayheadTime: currentTime
        )

        let cutDur = roughCutDuration
        let savedPct = savedPercentage
        let rootOverride = customProjectsRoot

        if synchronous {
            do {
                let updatedList = try ProjectPersistenceService.saveSnapshot(
                    snapshot,
                    roughCutDuration: cutDur,
                    savedPercentage: savedPct,
                    rootDirectory: rootOverride
                )
                recentProjects = updatedList
                refreshRecentProjectAvailability()
                autoSaveErrorMessage = nil
            } catch {
                autoSaveErrorMessage = "自动保存失败：\(error.localizedDescription)"
            }
            return
        }

        autoSaveWriteTask?.cancel()
        autoSaveWriteTask = Task { [weak self] in
            do {
                let updatedList = try await Task.detached(priority: .utility) {
                    try ProjectPersistenceService.saveSnapshot(
                        snapshot,
                        roughCutDuration: cutDur,
                        savedPercentage: savedPct,
                        rootDirectory: rootOverride
                    )
                }.value
                guard !Task.isCancelled, let self else { return }
                self.recentProjects = updatedList
                self.refreshRecentProjectAvailability()
                if self.autoSaveErrorMessage != nil {
                    self.autoSaveErrorMessage = nil
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.autoSaveErrorMessage = "自动保存失败：\(error.localizedDescription)"
            }
        }
    }

    public func openRecentProject(_ summary: SavedProjectSummary) {
        guard !isProcessingMedia, !isExporting else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: summary.mediaPath) else {
            refreshRecentProjectAvailability()
            presentError(
                PaperCutUserError(
                    title: "原素材文件已移动或外置盘未挂载",
                    message: "原路径「\(summary.mediaPath)」暂时无法访问。若外置硬盘已拔出请重新连接，或直接重新定位移动后的原视频以保留全部粗剪进度。",
                    actionKind: .relinkSavedProject(id: summary.id),
                    technicalDetail: "Missing media path for snapshot id=\(summary.id): \(summary.mediaPath)"
                )
            )
            return
        }
        importMedia(from: summary.mediaURL, forceRetranscribe: false)
    }

    /// 重新定位被移动的原素材，并无损迁移原快照的全部粗剪与字幕进度
    public func relinkSavedProject(id: String) {
        let panel = NSOpenPanel()
        panel.title = "重新定位原素材以恢复粗剪进度"
        panel.prompt = "定位并恢复"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio, .wav, .mp3, .mpeg4Audio]

        guard panel.runModal() == .OK, let newURL = panel.url else { return }

        do {
            try AudioWaveformExtractor.validateMediaFileURL(newURL)
        } catch {
            presentError(ErrorHumanizer.map(error, context: .mediaImport))
            return
        }

        if let oldSnapshot = ProjectPersistenceService.loadSnapshot(byID: id, rootDirectory: customProjectsRoot) {
            restoreFromSnapshot(oldSnapshot, mediaURL: newURL)
            if let newIdentity = ProjectPersistenceService.mediaIdentity(for: newURL),
               newIdentity.id != id {
                ProjectPersistenceService.removeProject(id: id, rootDirectory: customProjectsRoot)
            }
            flushAutoSaveNow(synchronous: false)
        } else {
            importMedia(from: newURL, forceRetranscribe: false)
        }
    }

    public func removeRecentProject(_ summary: SavedProjectSummary) {
        ProjectPersistenceService.removeProject(id: summary.id, rootDirectory: customProjectsRoot)
        refreshRecentProjects()
    }

    @discardableResult
    public func promptChooseProjectsRootDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择自动保存工程库目录"
        panel.message = "粗剪进度与逐字稿快照将集中保存在此目录（仅 KB 级 JSON，不污染原视频文件夹）"
        panel.prompt = "设为工程库目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = resolvedProjectsRootDirectory

        if panel.runModal() == .OK, let url = panel.url {
            customProjectsRoot = url
            autoSaveErrorMessage = nil
            flushAutoSaveNow(synchronous: false)
            return url
        }
        return nil
    }

    // MARK: - 1. 三档语音模型切换、严格目录授权弹窗与下载生命周期

    public func selectSpeechEngine(_ kind: SpeechEngineKind) {
        clearError()
        let changed = (selectedEngine != kind)
        selectedEngine = kind
        refreshEnvironmentCaches()
        if kind.requiresExternalStorage && !(engineReadiness[kind] ?? false) {
            promptAuthorizeAndDownloadExternalModel(kind)
        } else if changed {
            requestModelStatusRefresh()
        }
    }

    public func requestModelStatusRefresh() {
        modelStatusTask?.cancel()
        modelStatusTask = Task { [weak self] in
            await self?.refreshModelStatus()
        }
    }

    public func refreshModelStatus() async {
        // 下载进行中严禁把进度条冲刷回 .checking
        if modelDownloadTask != nil {
            if case .downloading = modelState {
                refreshEnvironmentCaches()
                return
            }
        }

        modelStatusRequestID &+= 1
        let requestID = modelStatusRequestID
        refreshEnvironmentCaches()
        modelState = .checking

        let engine = currentTranscriber()
        let state = await engine.checkModelStatus()

        guard requestID == modelStatusRequestID, !Task.isCancelled else { return }
        if case .downloading = modelState, modelDownloadTask != nil {
            return
        }
        modelState = state
        refreshEnvironmentCaches()
        if case .unavailable(let err) = state {
            presentError(err)
        }
    }

    /// 首次或下载未就绪外置模型前，强制弹窗说明体积并由用户亲手选定存储目录后才开始下载
    public func promptAuthorizeAndDownloadExternalModel(_ kind: SpeechEngineKind) {
        guard kind.requiresExternalStorage else {
            startModelDownload()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "下载「\(kind.toolbarShortName)」离线语音模型"
        alert.informativeText = "预计下载体积：\(kind.approxDownloadSizeDescription)。\n\n为保护主硬盘空间，请在下一步选择模型存放文件夹（推荐选择外置移动硬盘目录，全程本地离线运行）。"
        alert.addButton(withTitle: "选择存放文件夹并下载…")
        alert.addButton(withTitle: "暂不下载")

        guard alert.runModal() == .alertFirstButtonReturn else {
            requestModelStatusRefresh()
            return
        }

        guard let chosenDir = promptChooseExternalModelsDirectory(forDownloading: kind) else {
            requestModelStatusRefresh()
            return
        }
        startExternalModelDownload(kind: kind, into: chosenDir)
    }

    @discardableResult
    public func promptChooseExternalModelsDirectory(forDownloading kind: SpeechEngineKind? = nil) -> URL? {
        let panel = NSOpenPanel()
        if let kind {
            panel.title = "选择「\(kind.toolbarShortName)」离线模型的存放文件夹"
            panel.prompt = "同意并下载到此文件夹"
        } else {
            panel.title = "选择外置高精度语音模型库目录"
            panel.prompt = "设为模型目录"
        }
        panel.message = "模型与离线推理运行时将完整存放在该目录下，不会写入系统主盘缓存"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = resolvedExternalModelsDirectory ?? ExternalModelManager.suggestedInitialPickerDirectory()

        if panel.runModal() == .OK, let url = panel.url {
            ExternalModelManager.setAuthorizedModelsRootDirectory(url)
            refreshEnvironmentCaches()
            if kind == nil {
                requestModelStatusRefresh()
            }
            return url
        }
        return nil
    }

    public func startModelDownload() {
        if selectedEngine.requiresExternalStorage {
            if let existingAuthorized = resolvedExternalModelsDirectory {
                startExternalModelDownload(kind: selectedEngine, into: existingAuthorized)
            } else {
                promptAuthorizeAndDownloadExternalModel(selectedEngine)
            }
            return
        }

        modelStatusTask?.cancel()
        modelDownloadTask?.cancel()
        clearError()
        modelState = .downloading(progress: 0.02, statusText: "正在准备下载中文离线语音包…")

        let engine = currentTranscriber()
        modelDownloadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.modelDownloadTask = nil }
            do {
                try await engine.downloadModel { fraction, desc in
                    Task { @MainActor [weak self] in
                        self?.modelState = .downloading(progress: fraction, statusText: desc)
                    }
                }
                let updated = await engine.checkModelStatus()
                self.modelState = updated
                self.refreshEnvironmentCaches()
                if updated.isReady, self.metadata != nil, self.words.isEmpty, !self.isProcessingMedia {
                    await self.retranscribeCurrentMediaAsync(recordUndo: false)
                }
            } catch {
                if Task.isCancelled {
                    self.modelState = await engine.checkModelStatus()
                    self.refreshEnvironmentCaches()
                    return
                }
                let humanized = ErrorHumanizer.map(error, context: .modelDownload)
                self.modelState = .needsDownload(localeIdentifier: self.selectedEngine.rawValue)
                self.presentError(humanized)
            }
        }
    }

    private func startExternalModelDownload(kind: SpeechEngineKind, into authorizedDir: URL) {
        modelStatusTask?.cancel()
        modelDownloadTask?.cancel()
        clearError()
        selectedEngine = kind
        modelState = .downloading(progress: 0.01, statusText: "正在连接下载 \(kind.toolbarShortName)…")

        modelDownloadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.modelDownloadTask = nil }
            do {
                try await ExternalModelManager.downloadAndInstall(engine: kind, into: authorizedDir) { fraction, desc in
                    Task { @MainActor [weak self] in
                        self?.modelState = .downloading(progress: fraction, statusText: desc)
                    }
                }
                self.modelDownloadTask = nil
                await self.refreshModelStatus()
                if self.modelState.isReady, self.metadata != nil, self.words.isEmpty, !self.isProcessingMedia {
                    await self.retranscribeCurrentMediaAsync(recordUndo: false)
                }
            } catch {
                self.modelDownloadTask = nil
                if Task.isCancelled {
                    await self.refreshModelStatus()
                    return
                }
                let humanized = ErrorHumanizer.map(error, context: .modelDownload)
                self.modelState = .needsDownload(localeIdentifier: kind.rawValue)
                self.refreshEnvironmentCaches()
                self.presentError(humanized)
            }
        }
    }

    public func cancelModelDownload() {
        modelDownloadTask?.cancel()
        modelDownloadTask = nil
        requestModelStatusRefresh()
    }

    public func performRecoveryAction(_ kind: RecoveryActionKind) {
        clearError()
        switch kind {
        case .downloadModel:
            startModelDownload()
        case .retryTranscription:
            retranscribeCurrentMedia()
        case .retryExport:
            retryLastFileExport()
        case .retryJianyingImport:
            importDirectlyToJianying()
        case .chooseJianyingDraftRoot:
            if promptChooseJianyingDraftRoot() != nil {
                importDirectlyToJianying()
            }
        case .relinkSavedProject(let id):
            relinkSavedProject(id: id)
        case .openLanguageSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        case .chooseAnotherFile:
            promptOpenMediaPanel()
        case .none:
            break
        }
    }

    // MARK: - 2. 导入媒体（优先 0 秒命中自动保存快照，否则流式抽音轨+转写+自动标删 NG/口癖）

    public func promptOpenMediaPanel() {
        if isExporting {
            presentError(ErrorHumanizer.map(PaperCutDomainError.exportInProgressCannotSwitch, context: .mediaImport))
            return
        }
        let panel = NSOpenPanel()
        panel.title = "选择口播视频或音频文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio, .wav, .mp3, .mpeg4Audio]

        if panel.runModal() == .OK, let url = panel.url {
            importMedia(from: url)
        }
    }

    @discardableResult
    public func promptChooseExportDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择粗剪视频与 SRT 字幕的保存文件夹"
        panel.message = "将导出 <原片名>_roughcut.mp4 与时间轴重对齐的 .srt 字幕（自动防重名，不覆盖原片）"
        panel.prompt = "保存到此文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if let lastDir = customExportDirectory,
           fm.fileExists(atPath: lastDir.path, isDirectory: &isDir),
           isDir.boolValue {
            panel.directoryURL = lastDir
        } else if fm.fileExists(atPath: "/Volumes/Files", isDirectory: &isDir), isDir.boolValue {
            panel.directoryURL = URL(fileURLWithPath: "/Volumes/Files", isDirectory: true)
        } else if let srcDir = metadata?.url.deletingLastPathComponent() {
            panel.directoryURL = srcDir
        }

        if panel.runModal() == .OK, let url = panel.url {
            customExportDirectory = url
            return url
        }
        return nil
    }

    @discardableResult
    public func promptChooseJianyingDraftRoot() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择剪映专业版草稿库目录（com.lveditor.draft）"
        panel.message = "可在剪映「全局设置 → 草稿位置」查看路径，默认位于 ~/Movies/JianyingPro/User Data/Projects/com.lveditor.draft"
        panel.prompt = "设为剪映草稿库"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        if let current = resolvedJianyingDraftRoot {
            panel.directoryURL = current
        }

        if panel.runModal() == .OK, let url = panel.url {
            customJianyingDraftRoot = url
            return url
        }
        return nil
    }

    public func cancelMediaImport() {
        importRequestID &+= 1
        activeImportTask?.cancel()
        activeImportTask = nil
        isProcessingMedia = false
        pendingImportFilename = nil
        processingProgress = 0
        processingStatusText = ""
        if metadata != nil && words.isEmpty && silences.isEmpty {
            closeCurrentProjectToHome()
        }
    }

    public func closeCurrentProjectToHome() {
        guard !isExporting, !isImportingToJianying else { return }
        autoSaveDebounceTask?.cancel()
        flushAutoSaveNow(synchronous: false)
        importRequestID &+= 1
        activeImportTask?.cancel()
        activeImportTask = nil
        pausePlayback()
        clearError()

        if let oldWAV = extractedWAVURL {
            AudioWaveformExtractor.cleanupSessionDirectory(containing: oldWAV)
        }

        metadata = nil
        pendingImportFilename = nil
        extractedWAVURL = nil
        waveform = nil
        words = []
        silences = []
        selectedWordIDs.removeAll()
        lastClickedWordID = nil
        dragSelectionAnchorID = nil
        editingWordID = nil
        editingTargetWordIDs = []
        undoStack.removeAll()
        redoStack.removeAll()
        syncUndoFlags()
        lastExportArtifacts = nil
        lastJianyingDraft = nil
        transcribedEngineOfCurrentMedia = nil
        currentTime = 0
        player.replaceCurrentItem(with: nil)
        rebuildTimelineAndSubtitleCaches()
        refreshRecentProjects()
    }

    public func importMedia(from url: URL, forceRetranscribe: Bool = false) {
        if isExporting {
            presentError(ErrorHumanizer.map(PaperCutDomainError.exportInProgressCannotSwitch, context: .mediaImport))
            return
        }

        do {
            try AudioWaveformExtractor.validateMediaFileURL(url)
        } catch {
            presentError(ErrorHumanizer.map(error, context: .mediaImport))
            return
        }

        // 切换新素材前先将上一个工程同步刷盘，严防丢进度
        autoSaveDebounceTask?.cancel()
        flushAutoSaveNow(synchronous: true)

        importRequestID &+= 1
        let myImportID = importRequestID
        activeImportTask?.cancel()
        pausePlayback()
        clearError()

        if let oldWAV = extractedWAVURL {
            AudioWaveformExtractor.cleanupSessionDirectory(containing: oldWAV)
            extractedWAVURL = nil
        }

        // 快路径：命中未过期的自动保存工程快照 -> 0 秒秒恢复现场，免抽音轨免重转写
        if !forceRetranscribe,
           let savedSnapshot = ProjectPersistenceService.loadSnapshot(
               forMediaURL: url,
               rootDirectory: customProjectsRoot
           ) {
            restoreFromSnapshot(savedSnapshot, mediaURL: url)
            return
        }

        // 切入新素材时立即清空旧片画面与元数据，避免旧片与新片进度错位
        self.metadata = nil
        self.waveform = nil
        self.player.replaceCurrentItem(with: nil)
        self.pendingImportFilename = url.lastPathComponent
        self.isProcessingMedia = true
        self.processingProgress = 0.05
        self.processingStatusText = "正在抽取「\(url.lastPathComponent)」音轨与分贝波形…"
        self.lastExportArtifacts = nil
        self.lastJianyingDraft = nil
        self.selectedWordIDs.removeAll()
        self.lastClickedWordID = nil
        self.dragSelectionAnchorID = nil
        self.editingWordID = nil
        self.editingTargetWordIDs = []
        self.undoStack.removeAll()
        self.redoStack.removeAll()
        self.syncUndoFlags()
        self.pendingGestureSnapshot = nil
        self.interactiveSessionDidMutate = false
        self.words = []
        self.silences = []
        self.transcribedEngineOfCurrentMedia = nil
        self.currentTime = 0
        self.rebuildTimelineAndSubtitleCaches()

        activeImportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let payload = try await AudioWaveformExtractor.extract(from: url)
                guard myImportID == self.importRequestID, !Task.isCancelled else {
                    AudioWaveformExtractor.cleanupSessionDirectory(containing: payload.mono16kWAVURL)
                    return
                }

                self.metadata = payload.metadata
                self.pendingImportFilename = nil
                self.extractedWAVURL = payload.mono16kWAVURL
                self.waveform = payload.waveform
                self.currentTime = 0

                self.isRestoringSnapshot = true
                self.subtitleSettings.maxCharsPerLine = SubtitleSettings.recommendedMaxChars(
                    isVertical: payload.metadata.isVertical
                )
                self.isRestoringSnapshot = false

                let item = AVPlayerItem(url: url)
                self.player.replaceCurrentItem(with: item)
                self.recalculateSilences(recordUndo: false)

                await self.refreshModelStatus()
                guard myImportID == self.importRequestID, !Task.isCancelled else { return }

                switch self.modelState {
                case .ready:
                    await self.runTranscriptionOnCurrentAudio(expectedImportID: myImportID)
                case .needsDownload:
                    self.isProcessingMedia = false
                    if self.selectedEngine.requiresExternalStorage {
                        self.presentError(
                            ErrorHumanizer.map(
                                PaperCutDomainError.externalModelNotInstalled(self.selectedEngine),
                                context: .transcription
                            )
                        )
                    } else {
                        self.presentError(
                            ErrorHumanizer.map(PaperCutDomainError.modelNotInstalled, context: .transcription)
                        )
                    }
                case .downloading:
                    self.isProcessingMedia = false
                case .unavailable(let err):
                    self.isProcessingMedia = false
                    self.presentError(err)
                case .checking:
                    await self.runTranscriptionOnCurrentAudio(expectedImportID: myImportID)
                }
            } catch {
                guard myImportID == self.importRequestID else { return }
                self.isProcessingMedia = false
                self.pendingImportFilename = nil
                if !(error is CancellationError) && !Task.isCancelled {
                    self.presentError(ErrorHumanizer.map(error, context: .mediaImport))
                }
            }
        }
    }

    private func restoreFromSnapshot(_ snapshot: ProjectSnapshot, mediaURL: URL) {
        isRestoringSnapshot = true
        defer { isRestoringSnapshot = false }

        isProcessingMedia = false
        pendingImportFilename = nil
        lastExportArtifacts = nil
        lastJianyingDraft = nil
        selectedWordIDs.removeAll()
        lastClickedWordID = nil
        dragSelectionAnchorID = nil
        editingWordID = nil
        editingTargetWordIDs = []
        undoStack.removeAll()
        redoStack.removeAll()
        syncUndoFlags()
        pendingGestureSnapshot = nil
        interactiveSessionDidMutate = false

        metadata = MediaMetadata(
            url: mediaURL,
            duration: snapshot.metadata.duration,
            naturalSize: snapshot.metadata.naturalSize,
            frameRate: snapshot.metadata.frameRate,
            hasVideoTrack: snapshot.metadata.hasVideoTrack,
            hasAudioTrack: snapshot.metadata.hasAudioTrack
        )
        extractedWAVURL = nil
        waveform = snapshot.waveform
        silenceSettings = snapshot.silenceSettings
        autoCleanSettings = snapshot.autoCleanSettings
        subtitleSettings = snapshot.subtitleSettings
        words = snapshot.words
        silences = snapshot.silences
        transcribedEngineOfCurrentMedia = snapshot.engineKind

        let item = AVPlayerItem(url: mediaURL)
        player.replaceCurrentItem(with: item)
        rebuildTimelineAndSubtitleCaches()
        seek(to: snapshot.lastPlayheadTime)
        flushAutoSaveNow(synchronous: false)
    }

    /// 用当前选中的引擎对已打开素材重新转写（支持从 0s 快照态按需补抽临时 16kHz WAV，且前态可 ⌘Z 撤销）
    public func retranscribeCurrentMedia() {
        guard metadata != nil, !isProcessingMedia, !isExporting else { return }
        importRequestID &+= 1
        let myID = importRequestID
        activeImportTask?.cancel()
        pausePlayback()
        activeImportTask = Task { [weak self] in
            await self?.retranscribeCurrentMediaAsync(recordUndo: !(self?.words.isEmpty ?? true), expectedImportID: myID)
        }
    }

    private func retranscribeCurrentMediaAsync(recordUndo: Bool, expectedImportID: UInt64? = nil) async {
        guard let meta = metadata else { return }
        let targetID = expectedImportID ?? importRequestID
        await refreshModelStatus()
        guard targetID == importRequestID, !Task.isCancelled else { return }

        guard modelState.isReady else {
            if selectedEngine.requiresExternalStorage {
                promptAuthorizeAndDownloadExternalModel(selectedEngine)
            } else {
                startModelDownload()
            }
            return
        }

        if recordUndo {
            pushUndoSnapshot()
        }

        do {
            if extractedWAVURL == nil || !FileManager.default.fileExists(atPath: extractedWAVURL!.path) {
                isProcessingMedia = true
                processingProgress = 0.04
                processingStatusText = "正在准备 16kHz 音频流…"
                let payload = try await AudioWaveformExtractor.extract(from: meta.url)
                guard targetID == importRequestID, !Task.isCancelled else {
                    AudioWaveformExtractor.cleanupSessionDirectory(containing: payload.mono16kWAVURL)
                    return
                }
                extractedWAVURL = payload.mono16kWAVURL
                if waveform == nil {
                    waveform = payload.waveform
                }
            }
            await runTranscriptionOnCurrentAudio(expectedImportID: targetID)
        } catch {
            guard targetID == importRequestID else { return }
            isProcessingMedia = false
            if !(error is CancellationError) && !Task.isCancelled {
                presentError(ErrorHumanizer.map(error, context: .transcription))
            }
        }
    }

    public func runTranscriptionOnCurrentAudio(expectedImportID: UInt64? = nil) async {
        guard let wavURL = extractedWAVURL, let duration = metadata?.duration else { return }
        let targetID = expectedImportID ?? importRequestID
        clearError()
        isProcessingMedia = true
        processingProgress = 0.08
        let engineLabel = selectedEngine.toolbarShortName
        processingStatusText = "正在使用 \(engineLabel) 生成逐词时间轴…"

        let usedKind = selectedEngine
        let engine = currentTranscriber()
        do {
            let rawWords = try await engine.transcribe(audioURL: wavURL, totalDuration: duration) { progress in
                Task { @MainActor [weak self] in
                    guard let self, targetID == self.importRequestID else { return }
                    self.processingProgress = 0.08 + progress * 0.88
                    let pct = Int((progress * 100).rounded())
                    self.processingStatusText = "正在本地离线转写（\(engineLabel) · \(pct)%）…"
                }
            }
            guard targetID == self.importRequestID, !Task.isCancelled else { return }
            // 转写完成后自动跑 NG 重说句 & 口癖识别预标删
            let cleanedWords = FillerAndRetakeDetector.detectAndApply(
                in: rawWords,
                settings: self.autoCleanSettings
            )
            self.words = cleanedWords
            self.transcribedEngineOfCurrentMedia = usedKind
            self.reviewJumpCursor = 0
            self.rebuildTimelineAndSubtitleCaches()
            self.isProcessingMedia = false
            self.processingProgress = 1.0
            self.flushAutoSaveNow(synchronous: false)
        } catch {
            guard targetID == self.importRequestID else { return }
            self.isProcessingMedia = false
            if error is CancellationError || Task.isCancelled { return }
            if case PaperCutDomainError.modelNotInstalled = error {
                self.modelState = .needsDownload(localeIdentifier: "zh_CN")
            } else if case PaperCutDomainError.externalModelNotInstalled(let kind) = error {
                self.modelState = .needsDownload(localeIdentifier: kind.rawValue)
            }
            self.presentError(ErrorHumanizer.map(error, context: .transcription))
        }
    }

    // MARK: - 3. NG 重说句、口癖开关与跳帧试听审阅

    public func setAutoCutRetakes(_ shouldCut: Bool) {
        guard autoCleanSettings.autoCutRetakes != shouldCut else { return }
        pushUndoSnapshot()
        autoCleanSettings.autoCutRetakes = shouldCut
        words = FillerAndRetakeDetector.applyToggleStates(in: words, settings: autoCleanSettings)
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    public func setAutoCutFillers(_ shouldCut: Bool) {
        guard autoCleanSettings.autoCutFillers != shouldCut else { return }
        pushUndoSnapshot()
        autoCleanSettings.autoCutFillers = shouldCut
        words = FillerAndRetakeDetector.applyToggleStates(in: words, settings: autoCleanSettings)
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    public func updateCustomFillerWords(from rawInput: String) {
        let separators = CharacterSet(charactersIn: ",，、;；\n\t ")
        let parsed = rawInput
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let deduplicated = NSOrderedSet(array: parsed).compactMap { $0 as? String }
        guard deduplicated != autoCleanSettings.fillerWords else { return }

        pushUndoSnapshot()
        autoCleanSettings.fillerWords = deduplicated
        if !words.isEmpty {
            words = FillerAndRetakeDetector.detectAndApply(in: words, settings: autoCleanSettings)
            rebuildTimelineAndSubtitleCaches()
            scheduleDebouncedAutoSave()
        }
    }

    /// 审阅条「上一处 / 下一处」秒跳试听切点上下文（自动跳到被切点前 0.55 秒便于听衔接是否顺滑）
    public func jumpToAutoCutReview(step: Int) {
        guard !autoCutReviewRanges.isEmpty else { return }
        let count = autoCutReviewRanges.count
        reviewJumpCursor = ((reviewJumpCursor + step) % count + count) % count
        let target = autoCutReviewRanges[reviewJumpCursor]
        seek(to: max(0, target.start - 0.55))
    }

    // MARK: - 4. 静音滑块与单点微调（支持连续拖拽首尾单次撤销快照 + 拖拽期间轻量刷新）

    public func beginInteractiveEditUndoSession() {
        if pendingGestureSnapshot == nil {
            pendingGestureSnapshot = makeUndoSnapshot()
            interactiveSessionDidMutate = false
        }
    }

    public func commitInteractiveEditUndoSession() {
        guard let initial = pendingGestureSnapshot else { return }
        pendingGestureSnapshot = nil
        let didMutate = interactiveSessionDidMutate
        interactiveSessionDidMutate = false
        if didMutate {
            undoStack.append(initial)
            if undoStack.count > 60 { undoStack.removeFirst() }
            redoStack.removeAll()
            syncUndoFlags()
            rebuildTimelineAndSubtitleCaches()
            scheduleDebouncedAutoSave()
        }
    }

    public func handleSliderEditingChanged(_ isEditing: Bool) {
        if isEditing {
            beginInteractiveEditUndoSession()
        } else {
            commitInteractiveEditUndoSession()
        }
    }

    public func updateSilenceThreshold(_ db: Double) {
        let clamped = min(max(db, -60.0), -10.0)
        guard abs(silenceSettings.thresholdDB - clamped) > 0.01 else { return }
        silenceSettings.thresholdDB = clamped
        interactiveSessionDidMutate = true
        recalculateSilences(recordUndo: false, lightweight: pendingGestureSnapshot != nil)
    }

    public func updateSilenceMinDuration(_ sec: Double) {
        let clamped = min(max(sec, 0.15), 3.0)
        guard abs(silenceSettings.minDuration - clamped) > 0.001 else { return }
        silenceSettings.minDuration = clamped
        interactiveSessionDidMutate = true
        recalculateSilences(recordUndo: false, lightweight: pendingGestureSnapshot != nil)
    }

    public func updateSilencePadding(_ ms: Double) {
        let clamped = min(max(ms, 0.0), 400.0)
        guard abs(silenceSettings.paddingMs - clamped) > 0.1 else { return }
        silenceSettings.paddingMs = clamped
        interactiveSessionDidMutate = true
        recalculateSilences(recordUndo: false, lightweight: pendingGestureSnapshot != nil)
    }

    public func setAllSilencesCut(_ shouldCut: Bool) {
        pushUndoSnapshot()
        silenceSettings.autoCutSilences = shouldCut
        for idx in silences.indices {
            silences[idx].isCut = shouldCut
        }
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    public func toggleSilenceGap(id: UUID) {
        guard let idx = silences.firstIndex(where: { $0.id == id }) else { return }
        pushUndoSnapshot()
        silences[idx].isCut.toggle()
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    public func adjustSilenceBoundary(id: UUID, newEffectiveStart: Double? = nil, newEffectiveEnd: Double? = nil) {
        guard let idx = silences.firstIndex(where: { $0.id == id }) else { return }
        var gap = silences[idx]
        let padSec = silenceSettings.paddingMs / 1000.0
        let minSpan = 0.05

        if let s = newEffectiveStart {
            let clamped = min(max(gap.rawStart, s), gap.effectiveEnd - minSpan)
            gap.effectiveStart = clamped
            gap.manualStartDelta = clamped - (gap.rawStart + padSec)
        }
        if let e = newEffectiveEnd {
            let clamped = max(gap.effectiveStart + minSpan, min(gap.rawEnd, e))
            gap.effectiveEnd = clamped
            gap.manualEndDelta = clamped - (gap.rawEnd - padSec)
        }
        if silences[idx] != gap {
            silences[idx] = gap
            interactiveSessionDidMutate = true
            if pendingGestureSnapshot != nil {
                rebuildSilenceAndCutCachesOnly()
            } else {
                rebuildTimelineAndSubtitleCaches()
            }
        }
    }

    public var activeSilencePreset: SilenceRhythmPreset? {
        SilenceRhythmPreset.matching(silenceSettings)
    }

    public var currentSilencePresetLabel: String {
        activeSilencePreset?.shortLabel ?? "自定义"
    }

    public func applySilencePreset(_ preset: SilenceRhythmPreset) {
        pushUndoSnapshot()
        silenceSettings.autoCutSilences = true
        silenceSettings.thresholdDB = preset.thresholdDB
        silenceSettings.minDuration = preset.minDuration
        silenceSettings.paddingMs = preset.paddingMs
        recalculateSilences(recordUndo: false, resetCutStates: true)
        scheduleDebouncedAutoSave()
    }

    public func recalculateSilences(
        recordUndo: Bool,
        resetCutStates: Bool = false,
        lightweight: Bool = false
    ) {
        guard let waveform else { return }
        if recordUndo { pushUndoSnapshot() }
        silences = SilenceDetector.detect(
            in: waveform,
            settings: silenceSettings,
            previousGaps: silences,
            resetCutStates: resetCutStates
        )
        if lightweight {
            rebuildSilenceAndCutCachesOnly()
        } else {
            rebuildTimelineAndSubtitleCaches()
        }
    }

    // MARK: - 5. 文本粗剪（点击、拖选、双击/多词合并改字、⌥Return 强制断句、软删、查找替换、撤销重做）

    public func handleWordClick(_ word: TranscriptWord, shiftPressed: Bool, commandPressed: Bool) {
        seek(to: word.start)

        if shiftPressed, let anchorID = lastClickedWordID,
           let aIdx = wordIndexByID[anchorID],
           let bIdx = wordIndexByID[word.id] {
            let range = min(aIdx, bIdx)...max(aIdx, bIdx)
            selectedWordIDs = Set(words[range].map(\.id))
        } else if commandPressed {
            if selectedWordIDs.contains(word.id) {
                selectedWordIDs.remove(word.id)
            } else {
                selectedWordIDs.insert(word.id)
            }
            lastClickedWordID = word.id
        } else {
            selectedWordIDs = [word.id]
            lastClickedWordID = word.id
        }
    }

    public func beginDragWordSelection(anchorWordID: UUID) {
        dragSelectionAnchorID = anchorWordID
        lastClickedWordID = anchorWordID
        selectedWordIDs = [anchorWordID]
        if let idx = wordIndexByID[anchorWordID], idx < words.count {
            seek(to: words[idx].start)
        }
    }

    public func updateDragWordSelection(currentWordID: UUID) {
        guard let anchorID = dragSelectionAnchorID ?? lastClickedWordID,
              let aIdx = wordIndexByID[anchorID],
              let bIdx = wordIndexByID[currentWordID] else {
            return
        }
        let range = min(aIdx, bIdx)...max(aIdx, bIdx)
        let newSet = Set(words[range].map(\.id))
        if newSet != selectedWordIDs {
            selectedWordIDs = newSet
        }
    }

    public func endDragWordSelection() {
        dragSelectionAnchorID = nil
    }

    public func selectAllWords() {
        guard !words.isEmpty else { return }
        selectedWordIDs = Set(words.map(\.id))
        if lastClickedWordID == nil {
            lastClickedWordID = words.first?.id
        }
    }

    @discardableResult
    public func handleEscapeAction() -> Bool {
        if editingWordID != nil {
            editingWordID = nil
            editingTargetWordIDs = []
            return true
        }
        if isFindReplaceVisible {
            isFindReplaceVisible = false
            replaceFeedback = nil
            return true
        }
        if !selectedWordIDs.isEmpty {
            selectedWordIDs.removeAll()
            dragSelectionAnchorID = nil
            return true
        }
        return false
    }

    public func moveWordCursor(step: Int, extendSelection: Bool) {
        guard !words.isEmpty else { return }

        let currentIdx: Int
        if let anchor = lastClickedWordID, let idx = wordIndexByID[anchor] {
            currentIdx = idx
        } else if let active = activePlayingWordID, let idx = wordIndexByID[active] {
            currentIdx = idx
        } else {
            currentIdx = step >= 0 ? -1 : words.count
        }

        let nextIdx = min(max(0, currentIdx + step), words.count - 1)
        let targetWord = words[nextIdx]
        seek(to: targetWord.start)

        if extendSelection {
            selectedWordIDs.insert(targetWord.id)
        } else {
            selectedWordIDs = [targetWord.id]
        }
        lastClickedWordID = targetWord.id
    }

    public func toggleDeleteSelectedWords() {
        guard !selectedWordIDs.isEmpty else { return }
        pushUndoSnapshot()
        let shouldDelete = selectedWordsHaveUndeleted
        for id in selectedWordIDs {
            if let idx = wordIndexByID[id], idx < words.count {
                words[idx].isDeleted = shouldDelete
                words[idx].deletionReason = shouldDelete ? .manual : nil
            }
        }
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    public func softDeleteSelectedWords() {
        guard !selectedWordIDs.isEmpty, selectedWordsHaveUndeleted else { return }
        pushUndoSnapshot()
        for id in selectedWordIDs {
            if let idx = wordIndexByID[id], idx < words.count {
                words[idx].isDeleted = true
                words[idx].deletionReason = .manual
            }
        }
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    public func restoreSelectedWords() {
        guard !selectedWordIDs.isEmpty else { return }
        let hasDeleted = selectedWordIDs.contains { id in
            guard let idx = wordIndexByID[id], idx < words.count else { return false }
            return words[idx].isDeleted
        }
        guard hasDeleted else { return }
        pushUndoSnapshot()
        for id in selectedWordIDs {
            if let idx = wordIndexByID[id], idx < words.count {
                words[idx].isDeleted = false
                words[idx].deletionReason = nil
            }
        }
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    /// 双击单个词触发改字（若该词已在多词选区内，则直接进入多词合并改字）
    public func beginEditingWord(_ word: TranscriptWord) {
        if selectedWordIDs.count > 1 && selectedWordIDs.contains(word.id) {
            beginEditingSelectedWords()
            return
        }
        selectedWordIDs = [word.id]
        lastClickedWordID = word.id
        editingTargetWordIDs = [word.id]
        editingWordID = word.id
        editingWordDraft = word.text
    }

    /// 选中 1~N 个词按 Return 或点击「改字/合并改字」：自动按时间顺序拼接草稿并合并首尾时间码
    public func beginEditingSelectedWords() {
        guard !selectedWordIDs.isEmpty else { return }
        let ordered = selectedWordIDs
            .compactMap { id -> TranscriptWord? in
                guard let idx = wordIndexByID[id], idx < words.count else { return nil }
                return words[idx]
            }
            .sorted { $0.start < $1.start }
        guard let anchor = ordered.last else { return }
        editingTargetWordIDs = ordered.map(\.id)
        editingWordID = anchor.id
        editingWordDraft = SubtitleFormatter.joinTokensPreservingLatinSpacing(ordered.map(\.text))
    }

    public func commitEditingWord() {
        let targets = editingTargetWordIDs.isEmpty
            ? (editingWordID.map { [$0] } ?? [])
            : editingTargetWordIDs
        let targetIndices = targets.compactMap { wordIndexByID[$0] }.sorted()
        guard let firstIdx = targetIndices.first, let lastIdx = targetIndices.last else {
            editingWordID = nil
            editingTargetWordIDs = []
            return
        }

        let cleaned = editingWordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        pushUndoSnapshot()

        if cleaned.isEmpty {
            for idx in targetIndices {
                words[idx].isDeleted = true
                words[idx].deletionReason = .manual
            }
        } else if targetIndices.count == 1 {
            if cleaned != words[firstIdx].text || words[firstIdx].isDeleted {
                words[firstIdx].text = cleaned
                words[firstIdx].isDeleted = false
                words[firstIdx].deletionReason = nil
            } else {
                _ = undoStack.popLast()
                syncUndoFlags()
            }
        } else {
            let endTime = words[lastIdx].end
            let keepBreak = words[lastIdx].manualLineBreakAfter
            let keepID = words[firstIdx].id
            words[firstIdx].text = cleaned
            words[firstIdx].end = max(words[firstIdx].start + 0.02, endTime)
            words[firstIdx].isDeleted = false
            words[firstIdx].deletionReason = nil
            words[firstIdx].manualLineBreakAfter = keepBreak

            let absorbedIDs = Set(targetIndices.dropFirst().map { words[$0].id })
            words.removeAll { absorbedIDs.contains($0.id) }
            selectedWordIDs = [keepID]
            lastClickedWordID = keepID
        }

        editingWordID = nil
        editingTargetWordIDs = []
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    /// ⌥Return 或右键：在选中末尾词后插入/取消强制字幕断句符 ↵
    public func toggleManualLineBreakOnSelection(targetWordOverride: TranscriptWord? = nil) {
        let targetID: UUID?
        if let override = targetWordOverride {
            targetID = override.id
        } else {
            targetID = selectedWordIDs
                .compactMap { id -> TranscriptWord? in
                    guard let idx = wordIndexByID[id], idx < words.count else { return nil }
                    return words[idx]
                }
                .max(by: { $0.start < $1.start })?.id
        }
        guard let id = targetID,
              let idx = wordIndexByID[id],
              idx < words.count else {
            return
        }
        pushUndoSnapshot()
        words[idx].manualLineBreakAfter.toggle()
        rebuildSubtitleCacheOnly()
        scheduleDebouncedAutoSave()
    }

    public func replaceAllOccurrences() {
        let target = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !words.isEmpty else { return }
        let replacement = replaceQuery.trimmingCharacters(in: .newlines)

        let outcome = TranscriptReplacer.replaceAll(in: words, find: target, replace: replacement)
        if outcome.hitCount > 0 {
            pushUndoSnapshot()
            words = outcome.updatedWords
            selectedWordIDs.removeAll()
            editingWordID = nil
            editingTargetWordIDs = []
            rebuildTimelineAndSubtitleCaches()
            scheduleDebouncedAutoSave()
            replaceFeedback = replacement.isEmpty ? "已软删 \(outcome.hitCount) 处" : "已替换 \(outcome.hitCount) 处"
        } else {
            replaceFeedback = "未找到「\(target)」"
        }
    }

    public func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        redoStack.append(makeUndoSnapshot())
        applyUndoSnapshot(snapshot)
        syncUndoFlags()
    }

    public func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        undoStack.append(makeUndoSnapshot())
        applyUndoSnapshot(snapshot)
        syncUndoFlags()
    }

    private func makeUndoSnapshot() -> UndoSnapshot {
        UndoSnapshot(
            words: words,
            silences: silences,
            silenceSettings: silenceSettings,
            autoCleanSettings: autoCleanSettings,
            subtitleSettings: subtitleSettings
        )
    }

    private func applyUndoSnapshot(_ snapshot: UndoSnapshot) {
        isRestoringSnapshot = true
        words = snapshot.words
        silences = snapshot.silences
        silenceSettings = snapshot.silenceSettings
        autoCleanSettings = snapshot.autoCleanSettings
        subtitleSettings = snapshot.subtitleSettings
        isRestoringSnapshot = false

        selectedWordIDs.removeAll()
        dragSelectionAnchorID = nil
        editingWordID = nil
        editingTargetWordIDs = []
        rebuildTimelineAndSubtitleCaches()
        scheduleDebouncedAutoSave()
    }

    private func pushUndoSnapshot() {
        undoStack.append(makeUndoSnapshot())
        if undoStack.count > 60 {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
        syncUndoFlags()
    }

    // MARK: - 6. 播放控制与 O(log N) 60Hz 无缝跳切预览（零 Task 堆分配）

    public func togglePlayPause() {
        guard metadata != nil else { return }
        if isPlaying {
            pausePlayback()
        } else {
            startPlayback()
        }
    }

    public func startPlayback() {
        guard let duration = metadata?.duration else { return }
        if currentTime >= duration - 0.05 {
            seek(to: keepRanges.first?.start ?? 0)
        } else if skipCutsInPreview,
                  let target = TimelineSplicer.skipTargetIfInCut(currentTime: currentTime, cutRanges: cutRanges) {
            seek(to: target)
        }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    public func pausePlayback() {
        player.pause()
        if isPlaying {
            isPlaying = false
            scheduleDebouncedAutoSave()
        }
    }

    public func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if isPlaying {
            player.rate = rate
        }
    }

    public func seek(to seconds: Double) {
        let maxDur = metadata?.duration ?? 0
        let clamped = min(max(0, seconds), maxDur)
        currentTime = clamped
        syncPlayheadHighlights(at: clamped)
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    public func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    private func setupPlayerTimeObserver() {
        let interval = CMTime(value: 1, timescale: 60)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            MainActor.assumeIsolated {
                guard let self else { return }
                let sec = cmTime.seconds
                guard sec.isFinite else { return }
                self.playhead.update(sec)
                self.syncPlayheadHighlights(at: sec)

                guard self.isPlaying, self.skipCutsInPreview, !self.isPerformingAutoSkipSeek else { return }
                if let skipTarget = TimelineSplicer.skipTargetIfInCut(currentTime: sec, cutRanges: self.cutRanges) {
                    let maxDur = self.metadata?.duration ?? 0
                    if skipTarget >= maxDur - 0.03 {
                        self.pausePlayback()
                        self.seek(to: self.keepRanges.first?.start ?? 0)
                    } else {
                        self.isPerformingAutoSkipSeek = true
                        let targetCM = CMTime(seconds: skipTarget, preferredTimescale: 600)
                        self.player.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    self?.isPerformingAutoSkipSeek = false
                                }
                            }
                        }
                    }
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let endedItemID = (notification.object as? AVPlayerItem).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
                guard let self else { return }
                if let endedItemID,
                   let currentItem = self.player.currentItem,
                   endedItemID != ObjectIdentifier(currentItem) {
                    return
                }
                self.isPlaying = false
            }
        }
    }

    // MARK: - 7. 一键无损导入剪映（主动作 ⌘E）与弹窗选目录另存视频+SRT（次级动作 ⇧⌘E）

    public func importDirectlyToJianying() {
        guard let metadata, !isImportingToJianying else { return }
        let ranges = keepRanges
        guard !ranges.isEmpty, roughCutDuration >= 0.04 else {
            presentError(ErrorHumanizer.map(PaperCutDomainError.nothingLeftToExport, context: .export))
            return
        }

        pausePlayback()
        flushAutoSaveNow(synchronous: false)
        clearError()

        let draftRootURL: URL
        if let detected = resolvedJianyingDraftRoot {
            draftRootURL = detected
        } else if let chosen = promptChooseJianyingDraftRoot() {
            draftRootURL = chosen
        } else {
            return
        }

        let proposedDraftName = JianyingDraftExporter.makeUniqueDraftName(for: metadata.url, in: draftRootURL)
        let cues = subtitleCues
        let fadeMs = autoCleanSettings.audioCrossfadeMs
        isImportingToJianying = true

        activeJianyingTask?.cancel()
        activeJianyingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let runningState = await JianyingAppController.inspectRunningState()
                try Task.checkCancellation()

                let shouldTerminateFirst: Bool
                let shouldLaunchAfterWrite: Bool
                let shouldRegisterInRootMeta: Bool

                switch runningState {
                case .notRunning:
                    shouldTerminateFirst = false
                    shouldLaunchAfterWrite = true
                    shouldRegisterInRootMeta = true
                case .idleInTrayOrHome:
                    shouldTerminateFirst = true
                    shouldLaunchAfterWrite = true
                    shouldRegisterInRootMeta = true
                case .editingActiveProject(let currentProjectName):
                    switch JianyingAppController.promptActiveEditorConflict(
                        currentProjectName: currentProjectName,
                        proposedDraftBaseName: proposedDraftName
                    ) {
                    case .restartAndLoadNow:
                        shouldTerminateFirst = true
                        shouldLaunchAfterWrite = true
                        shouldRegisterInRootMeta = true
                    case .writeOnlyWithoutRestart:
                        shouldTerminateFirst = false
                        shouldLaunchAfterWrite = false
                        // 剪映正在运行时不修改 root_meta_info.json，避免被剪映内存索引回写覆盖
                        shouldRegisterInRootMeta = false
                    case .cancel:
                        self.isImportingToJianying = false
                        return
                    }
                }

                if shouldTerminateFirst {
                    let terminated = await JianyingAppController.gracefullyTerminateRunningJianying()
                    if !terminated {
                        self.isImportingToJianying = false
                        self.presentError(
                            PaperCutUserError(
                                title: "剪映专业版尚未完全退出",
                                message: "为防止剪映内存缓存覆盖草稿索引，本次导入已安全中止。请先手动退出剪映专业版（⌘Q），再点击「一键导入剪映」。",
                                actionKind: .retryJianyingImport,
                                technicalDetail: "gracefullyTerminateRunningJianying returned false after timeout"
                            )
                        )
                        return
                    }
                }
                try Task.checkCancellation()

                let sourceURL = metadata.url
                let draftArtifacts = try await Task.detached(priority: .userInitiated) {
                    try JianyingDraftExporter.exportDraft(
                        sourceURL: sourceURL,
                        metadata: metadata,
                        keepRanges: ranges,
                        cues: cues,
                        draftRootURL: draftRootURL,
                        audioCrossfadeMs: fadeMs,
                        registerInRootMeta: shouldRegisterInRootMeta
                    )
                }.value
                try Task.checkCancellation()

                self.lastJianyingDraft = draftArtifacts
                self.isImportingToJianying = false

                if shouldLaunchAfterWrite {
                    try await JianyingAppController.launchJianying(openingDraftID: draftArtifacts.draftID)
                }
            } catch is CancellationError {
                self.isImportingToJianying = false
            } catch {
                self.isImportingToJianying = false
                if !Task.isCancelled {
                    self.presentError(ErrorHumanizer.map(error, context: .export))
                }
            }
        }
    }

    public func openJianyingApp() {
        let draftID = lastJianyingDraft?.draftID
        Task { [weak self] in
            do {
                try await JianyingAppController.launchJianying(openingDraftID: draftID)
            } catch {
                self?.presentError(ErrorHumanizer.map(error, context: .export))
            }
        }
    }

    public func promptAndExportRoughCutFiles() {
        guard metadata != nil, !isExporting else { return }
        guard !keepRanges.isEmpty, roughCutDuration >= 0.04 else {
            presentError(ErrorHumanizer.map(PaperCutDomainError.nothingLeftToExport, context: .export))
            return
        }
        guard let targetDirectory = promptChooseExportDirectory() else {
            return
        }
        exportRoughCut(toDirectory: targetDirectory)
    }

    public func retryLastFileExport() {
        if let dir = customExportDirectory {
            exportRoughCut(toDirectory: dir)
        } else {
            promptAndExportRoughCutFiles()
        }
    }

    public func exportRoughCut(toDirectory targetDirectory: URL) {
        guard let metadata, !isExporting else { return }
        let ranges = keepRanges
        guard !ranges.isEmpty, roughCutDuration >= 0.04 else {
            presentError(ErrorHumanizer.map(PaperCutDomainError.nothingLeftToExport, context: .export))
            return
        }

        pausePlayback()
        flushAutoSaveNow(synchronous: false)
        clearError()
        isExporting = true
        exportProgress = 0.02

        let cues = subtitleCues
        let fadeMs = autoCleanSettings.audioCrossfadeMs

        activeExportTask?.cancel()
        activeExportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let artifacts = try await RoughCutExporter.export(
                    sourceURL: metadata.url,
                    metadata: metadata,
                    keepRanges: ranges,
                    cues: cues,
                    customOutputDirectory: targetDirectory,
                    audioCrossfadeMs: fadeMs
                ) { progress in
                    Task { @MainActor [weak self] in
                        self?.exportProgress = progress
                    }
                }
                self.lastExportArtifacts = artifacts
                self.isExporting = false
                self.exportProgress = 1.0
            } catch is CancellationError {
                self.isExporting = false
                self.exportProgress = 0
            } catch {
                self.isExporting = false
                if !Task.isCancelled {
                    self.presentError(ErrorHumanizer.map(error, context: .export))
                }
            }
        }
    }

    public func cancelExport() {
        activeExportTask?.cancel()
        activeExportTask = nil
        isExporting = false
        exportProgress = 0
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Error Presentation

    public func presentError(_ error: PaperCutUserError) {
        showTechnicalErrorDetail = false
        activeError = error
    }

    public func clearError() {
        activeError = nil
        showTechnicalErrorDetail = false
    }
}
