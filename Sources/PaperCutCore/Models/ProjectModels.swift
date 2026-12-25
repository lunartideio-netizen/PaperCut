import CoreGraphics
import Foundation

/// 半开时间区间 [start, end)（单位：秒）
public struct TimeIntervalRange: Sendable, Equatable, Hashable, Codable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        let clampedStart = start.isFinite ? max(0, start) : 0
        let safeEnd = end.isFinite ? end : clampedStart
        self.start = clampedStart
        self.end = max(clampedStart, safeEnd)
    }

    private enum CodingKeys: String, CodingKey {
        case start, end
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let s = try c.decodeIfPresent(Double.self, forKey: .start) ?? 0
        let e = try c.decodeIfPresent(Double.self, forKey: .end) ?? s
        self.init(start: s, end: e)
    }

    public var duration: Double {
        max(0, end - start)
    }

    public func contains(_ time: Double) -> Bool {
        time >= start && time < end
    }

    public func clamped(to maxDuration: Double) -> TimeIntervalRange {
        let upper = max(0, maxDuration)
        let s = min(max(0, start), upper)
        let e = min(max(s, end), upper)
        return TimeIntervalRange(start: s, end: e)
    }
}

/// 词汇软删除来源分类（支持独立开关 NG 重说句 / 口癖词，绝不误清用户手动删改）
public enum WordDeletionReason: String, Sendable, Equatable, Hashable, Codable {
    case manual
    case filler
    case retakeNG

    /// 手稿上显示在被删词旁的极简小角标（手动删词不挂角标，保持版面干净）
    public var badgeLabel: String? {
        switch self {
        case .manual: return nil
        case .filler: return "癖"
        case .retakeNG: return "NG"
        }
    }
}

/// 词级逐字稿单元（绑定精确时间区间，支持非破坏性软删、来源分类、原地合并改字与强制断句符）
public struct TranscriptWord: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: UUID
    public var text: String
    public let originalText: String
    public var start: Double
    public var end: Double
    public var isDeleted: Bool
    public var deletionReason: WordDeletionReason?
    /// 用户通过 ⌥Return 或右键在此词后插入的强制字幕断句符 ↵
    public var manualLineBreakAfter: Bool
    public var confidence: Double?

    public init(
        id: UUID = UUID(),
        text: String,
        originalText: String? = nil,
        start: Double,
        end: Double,
        isDeleted: Bool = false,
        deletionReason: WordDeletionReason? = nil,
        manualLineBreakAfter: Bool = false,
        confidence: Double? = nil
    ) {
        self.id = id
        self.text = text
        self.originalText = originalText ?? text
        self.start = max(0, start)
        self.end = max(self.start, end)
        self.isDeleted = isDeleted
        self.deletionReason = isDeleted ? (deletionReason ?? .manual) : deletionReason
        self.manualLineBreakAfter = manualLineBreakAfter
        self.confidence = confidence
    }

    public var duration: Double {
        max(0, end - start)
    }

    public var range: TimeIntervalRange {
        TimeIntervalRange(start: start, end: end)
    }

    /// 有效删除原因：若处于软删态且未标记原因，统一视作手动删除
    public var effectiveDeletionReason: WordDeletionReason? {
        guard isDeleted else { return nil }
        return deletionReason ?? .manual
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, originalText, start, end, isDeleted, deletionReason, manualLineBreakAfter, confidence
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let decodedText = try c.decode(String.self, forKey: .text)
        self.text = decodedText
        self.originalText = try c.decodeIfPresent(String.self, forKey: .originalText) ?? decodedText
        let s = max(0, try c.decode(Double.self, forKey: .start))
        let e = max(s, try c.decode(Double.self, forKey: .end))
        self.start = s
        self.end = e
        let deleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.isDeleted = deleted
        let reason = try c.decodeIfPresent(WordDeletionReason.self, forKey: .deletionReason)
        self.deletionReason = deleted ? (reason ?? .manual) : reason
        self.manualLineBreakAfter = try c.decodeIfPresent(Bool.self, forKey: .manualLineBreakAfter) ?? false
        self.confidence = try c.decodeIfPresent(Double.self, forKey: .confidence)
    }
}

/// 自动检测到的静音/气口区间（支持全局缓冲 + 波形轴单点边缘拖拽微调）
public struct SilenceGap: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: UUID
    public var rawStart: Double
    public var rawEnd: Double
    /// 经前后保留缓冲及手动微调后的实际切除起止点
    public var effectiveStart: Double
    public var effectiveEnd: Double
    /// 是否切除该静音段（用户可点击单个胶囊切换保留/切除）
    public var isCut: Bool
    /// 用户在通栏波形轴上手动拖拽的额外偏移（秒）
    public var manualStartDelta: Double
    public var manualEndDelta: Double

    public init(
        id: UUID = UUID(),
        rawStart: Double,
        rawEnd: Double,
        effectiveStart: Double,
        effectiveEnd: Double,
        isCut: Bool = true,
        manualStartDelta: Double = 0,
        manualEndDelta: Double = 0
    ) {
        self.id = id
        self.rawStart = rawStart.isFinite ? max(0, rawStart) : 0
        self.rawEnd = rawEnd.isFinite ? max(self.rawStart, rawEnd) : self.rawStart
        let safeEffStart = effectiveStart.isFinite ? effectiveStart : self.rawStart
        let safeEffEnd = effectiveEnd.isFinite ? effectiveEnd : self.rawEnd
        self.effectiveStart = min(self.rawEnd, max(self.rawStart, safeEffStart))
        self.effectiveEnd = max(self.effectiveStart, min(self.rawEnd, safeEffEnd))
        self.isCut = isCut
        self.manualStartDelta = manualStartDelta.isFinite ? manualStartDelta : 0
        self.manualEndDelta = manualEndDelta.isFinite ? manualEndDelta : 0
    }

    private enum CodingKeys: String, CodingKey {
        case id, rawStart, rawEnd, effectiveStart, effectiveEnd, isCut, manualStartDelta, manualEndDelta
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let rs = try c.decodeIfPresent(Double.self, forKey: .rawStart) ?? 0
        let re = try c.decodeIfPresent(Double.self, forKey: .rawEnd) ?? rs
        let es = try c.decodeIfPresent(Double.self, forKey: .effectiveStart) ?? rs
        let ee = try c.decodeIfPresent(Double.self, forKey: .effectiveEnd) ?? re
        let cut = try c.decodeIfPresent(Bool.self, forKey: .isCut) ?? true
        let ms = try c.decodeIfPresent(Double.self, forKey: .manualStartDelta) ?? 0
        let me = try c.decodeIfPresent(Double.self, forKey: .manualEndDelta) ?? 0
        self.init(id: id, rawStart: rs, rawEnd: re, effectiveStart: es, effectiveEnd: ee, isCut: cut, manualStartDelta: ms, manualEndDelta: me)
    }

    public var rawDuration: Double {
        max(0, rawEnd - rawStart)
    }

    public var cutDuration: Double {
        isCut ? max(0, effectiveEnd - effectiveStart) : 0
    }

    public var effectiveRange: TimeIntervalRange {
        TimeIntervalRange(start: effectiveStart, end: effectiveEnd)
    }
}

/// 稿纸流式排版的统一时间轴元素（文字 token 或静音胶囊）
public enum ManuscriptToken: Identifiable, Sendable, Equatable {
    case word(TranscriptWord)
    case silence(SilenceGap)

    public var id: UUID {
        switch self {
        case .word(let w): return w.id
        case .silence(let s): return s.id
        }
    }

    public var startTime: Double {
        switch self {
        case .word(let w): return w.start
        case .silence(let s): return s.rawStart
        }
    }

    public var endTime: Double {
        switch self {
        case .word(let w): return w.end
        case .silence(let s): return s.rawEnd
        }
    }

    public var isSilence: Bool {
        if case .silence = self { return true }
        return false
    }
}

/// 按自然停顿分段的稿纸段落（ID 优先锚定首词 UUID，避免调整气口阈值导致 LazyVStack 段落整块销毁重建）
public struct ManuscriptParagraph: Identifiable, Sendable, Equatable {
    public let id: String
    public let startTime: Double
    public var tokens: [ManuscriptToken]

    public init(id: String? = nil, startTime: Double, tokens: [ManuscriptToken]) {
        if let id {
            self.id = id
        } else if let firstWordID = tokens.compactMap({ tok -> UUID? in
            if case .word(let w) = tok { return w.id }
            return nil
        }).first {
            self.id = "para-w-\(firstWordID.uuidString)"
        } else if let firstID = tokens.first?.id.uuidString {
            self.id = "para-s-\(firstID)"
        } else {
            self.id = String(format: "para-%.3f", startTime)
        }
        self.startTime = startTime
        self.tokens = tokens
    }
}

/// 口播切气口三档节奏预设（归属 PaperCutCore 领域模型，支持直接单测）
public enum SilenceRhythmPreset: String, CaseIterable, Identifiable, Sendable, Equatable {
    case compact
    case standard
    case relaxed

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .relaxed: return "宽松"
        }
    }

    public var detailLabel: String {
        switch self {
        case .compact: return "强节奏 · 停顿 ≥0.30s 即切"
        case .standard: return "推荐平衡 · 停顿 ≥0.45s 切"
        case .relaxed: return "自然呼吸 · 停顿 ≥0.65s 切"
        }
    }

    public var thresholdDB: Double {
        switch self {
        case .compact: return -32
        case .standard: return -35
        case .relaxed: return -38
        }
    }

    public var minDuration: Double {
        switch self {
        case .compact: return 0.30
        case .standard: return 0.45
        case .relaxed: return 0.65
        }
    }

    public var paddingMs: Double {
        switch self {
        case .compact: return 55
        case .standard: return 80
        case .relaxed: return 110
        }
    }

    public static func matching(_ settings: SilenceSettings) -> SilenceRhythmPreset? {
        allCases.first { preset in
            abs(settings.thresholdDB - preset.thresholdDB) < 0.8
                && abs(settings.minDuration - preset.minDuration) < 0.03
                && abs(settings.paddingMs - preset.paddingMs) < 6
        }
    }
}

/// 去静音/气口三滑块配置
public struct SilenceSettings: Sendable, Equatable, Codable {
    public var thresholdDB: Double
    public var minDuration: Double
    public var paddingMs: Double
    public var autoCutSilences: Bool

    public init(
        thresholdDB: Double = -35.0,
        minDuration: Double = 0.45,
        paddingMs: Double = 80.0,
        autoCutSilences: Bool = true
    ) {
        self.thresholdDB = thresholdDB.isFinite ? max(-60, min(-10, thresholdDB)) : -35.0
        self.minDuration = minDuration.isFinite ? max(0.10, min(3.0, minDuration)) : 0.45
        self.paddingMs = paddingMs.isFinite ? max(0, min(400, paddingMs)) : 80.0
        self.autoCutSilences = autoCutSilences
    }

    private enum CodingKeys: String, CodingKey {
        case thresholdDB, minDuration, paddingMs, autoCutSilences
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            thresholdDB: try c.decodeIfPresent(Double.self, forKey: .thresholdDB) ?? -35.0,
            minDuration: try c.decodeIfPresent(Double.self, forKey: .minDuration) ?? 0.45,
            paddingMs: try c.decodeIfPresent(Double.self, forKey: .paddingMs) ?? 80.0,
            autoCutSilences: try c.decodeIfPresent(Bool.self, forKey: .autoCutSilences) ?? true
        )
    }
}

/// NG 重说句、口癖自动标删与切点顺滑保护设置
public struct AutoCleanSettings: Sendable, Equatable, Codable {
    public static let defaultFillerWords: [String] = [
        "呃", "啊", "嗯", "额", "那个", "就是说", "然后呢", "怎么说呢"
    ]

    public var autoCutRetakes: Bool
    public var autoCutFillers: Bool
    public var fillerWords: [String]
    /// 软删文字切点首尾防吞辅音保护余量（毫秒，默认 35ms，自动以相邻存活词边界夹紧）
    public var wordCutPaddingMs: Double
    /// 导出成片与剪映草稿片段首尾微型音频淡化时长（毫秒，默认 15ms，防硬切咔哒爆音）
    public var audioCrossfadeMs: Double

    public init(
        autoCutRetakes: Bool = true,
        autoCutFillers: Bool = true,
        fillerWords: [String] = Self.defaultFillerWords,
        wordCutPaddingMs: Double = 35.0,
        audioCrossfadeMs: Double = 15.0
    ) {
        self.autoCutRetakes = autoCutRetakes
        self.autoCutFillers = autoCutFillers
        self.fillerWords = fillerWords
        self.wordCutPaddingMs = wordCutPaddingMs.isFinite ? max(0, min(120, wordCutPaddingMs)) : 35.0
        self.audioCrossfadeMs = audioCrossfadeMs.isFinite ? max(0, min(50, audioCrossfadeMs)) : 15.0
    }

    private enum CodingKeys: String, CodingKey {
        case autoCutRetakes, autoCutFillers, fillerWords, wordCutPaddingMs, audioCrossfadeMs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            autoCutRetakes: try c.decodeIfPresent(Bool.self, forKey: .autoCutRetakes) ?? true,
            autoCutFillers: try c.decodeIfPresent(Bool.self, forKey: .autoCutFillers) ?? true,
            fillerWords: try c.decodeIfPresent([String].self, forKey: .fillerWords) ?? Self.defaultFillerWords,
            wordCutPaddingMs: try c.decodeIfPresent(Double.self, forKey: .wordCutPaddingMs) ?? 35.0,
            audioCrossfadeMs: try c.decodeIfPresent(Double.self, forKey: .audioCrossfadeMs) ?? 15.0
        )
    }
}

/// App 顶栏可选的本地离线语音识别引擎档位
public enum SpeechEngineKind: String, CaseIterable, Identifiable, Sendable, Equatable, Codable {
    case senseVoice
    case whisperTurbo
    case appleNative

    public var id: String { rawValue }

    public var toolbarShortName: String {
        switch self {
        case .senseVoice: return "SenseVoice 精转"
        case .whisperTurbo: return "Whisper Turbo"
        case .appleNative: return "macOS 原生"
        }
    }

    public var menuDisplayName: String {
        switch self {
        case .senseVoice: return "SenseVoice 极速口播版（推荐主力 · ~160MB）"
        case .whisperTurbo: return "Whisper Large-v3-Turbo（中英技术词 · ~540MB）"
        case .appleNative: return "macOS 原生语音引擎（0 体积系统内置）"
        }
    }

    public var detailDescription: String {
        switch self {
        case .senseVoice:
            return "阿里 FunASR 架构，中文口语标点、数字规范化与真实逐字声学时间戳最快最准"
        case .whisperTurbo:
            return "OpenAI 旗舰蒸馏大模型，适合重度英文专有名词与多语种混排口播"
        case .appleNative:
            return "调用 macOS 26 SpeechTranscriber，无需外置模型文件，适合轻量应急"
        }
    }

    /// 首次下载预计总大小（含 31MB 共享推理运行时）
    public var approxDownloadSizeDescription: String {
        switch self {
        case .senseVoice: return "约 189 MB（含共享原生推理引擎 31 MB + SenseVoice 模型 158 MB）"
        case .whisperTurbo: return "约 568 MB（含共享原生推理引擎 31 MB + Whisper Turbo 模型 537 MB）"
        case .appleNative: return "系统内置资产"
        }
    }

    public var requiresExternalStorage: Bool {
        self != .appleNative
    }
}

/// 字幕标点处理策略
public enum PunctuationPolicy: String, CaseIterable, Sendable, Equatable, Codable {
    case stripTrailingCommaPeriod
    case keepAll
    case stripAll

    public var displayName: String {
        switch self {
        case .stripTrailingCommaPeriod: return "去句末逗/句号（留？！）"
        case .keepAll: return "保留全部标点"
        case .stripAll: return "彻底去标点"
        }
    }

    public var toolbarShortLabel: String {
        switch self {
        case .stripTrailingCommaPeriod: return "智能去标点"
        case .keepAll: return "保留标点"
        case .stripAll: return "全去标点"
        }
    }
}

/// 字幕断句与排版设置
public struct SubtitleSettings: Sendable, Equatable, Codable {
    public var punctuationPolicy: PunctuationPolicy
    public var maxCharsPerLine: Int

    public init(
        punctuationPolicy: PunctuationPolicy = .stripTrailingCommaPeriod,
        maxCharsPerLine: Int = 18
    ) {
        self.punctuationPolicy = punctuationPolicy
        self.maxCharsPerLine = max(6, min(40, maxCharsPerLine))
    }

    private enum CodingKeys: String, CodingKey {
        case punctuationPolicy, maxCharsPerLine
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            punctuationPolicy: try c.decodeIfPresent(PunctuationPolicy.self, forKey: .punctuationPolicy) ?? .stripTrailingCommaPeriod,
            maxCharsPerLine: try c.decodeIfPresent(Int.self, forKey: .maxCharsPerLine) ?? 18
        )
    }

    public static func recommendedMaxChars(isVertical: Bool) -> Int {
        isVertical ? 12 : 18
    }
}

/// 单条对齐后的字幕条目
public struct SubtitleCue: Identifiable, Sendable, Equatable {
    public let id: Int
    public let start: Double
    public let end: Double
    public let sourceStart: Double
    public let sourceEnd: Double
    public let text: String

    public init(
        id: Int,
        start: Double,
        end: Double,
        sourceStart: Double,
        sourceEnd: Double,
        text: String
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.text = text
    }
}

/// 导入媒体的元数据
public struct MediaMetadata: Sendable, Equatable, Codable {
    public let url: URL
    public let duration: Double
    public let naturalSize: CGSize
    public let frameRate: Double
    public let hasVideoTrack: Bool
    public let hasAudioTrack: Bool

    public init(
        url: URL,
        duration: Double,
        naturalSize: CGSize,
        frameRate: Double,
        hasVideoTrack: Bool,
        hasAudioTrack: Bool
    ) {
        self.url = url
        self.duration = duration
        self.naturalSize = naturalSize
        self.frameRate = frameRate
        self.hasVideoTrack = hasVideoTrack
        self.hasAudioTrack = hasAudioTrack
    }

    public var isVertical: Bool {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return false }
        return naturalSize.height > naturalSize.width
    }

    public var aspectDescription: String {
        guard hasVideoTrack, naturalSize.width > 0, naturalSize.height > 0 else {
            return "纯音频"
        }
        return isVertical ? "竖屏 9:16" : "横屏 16:9"
    }
}

/// 降采样音频波形包络（用于毫秒级实时静音检测与 Canvas 波形渲染）
public struct WaveformEnvelope: Sendable, Equatable, Codable {
    public let binDuration: Double
    public let peaks: [Float]
    public let rmsDB: [Float]
    public let totalDuration: Double

    public init(binDuration: Double, peaks: [Float], rmsDB: [Float], totalDuration: Double) {
        self.binDuration = binDuration
        self.peaks = peaks
        self.rmsDB = rmsDB
        self.totalDuration = totalDuration
    }
}

/// 另存本地粗剪成片的最终产物信息
public struct ExportArtifacts: Sendable, Equatable {
    public let videoURL: URL
    public let srtURL: URL
    public let originalDuration: Double
    public let exportedDuration: Double

    public init(
        videoURL: URL,
        srtURL: URL,
        originalDuration: Double,
        exportedDuration: Double
    ) {
        self.videoURL = videoURL
        self.srtURL = srtURL
        self.originalDuration = originalDuration
        self.exportedDuration = exportedDuration
    }

    public var savedPercentage: Int {
        guard originalDuration > 0.1 else { return 0 }
        let ratio = max(0, min(1, 1.0 - (exportedDuration / originalDuration)))
        return Int((ratio * 100.0).rounded())
    }
}

/// 一键直达剪映生成的无损草稿产物信息
public struct JianyingDraftArtifacts: Sendable, Equatable {
    public let draftID: String
    public let draftName: String
    public let draftFolderURL: URL
    public let draftRootURL: URL
    public let clipCount: Int
    public let subtitleCount: Int
    public let originalDuration: Double
    public let exportedDuration: Double
    public let copiedTemporaryMedia: Bool

    public init(
        draftID: String,
        draftName: String,
        draftFolderURL: URL,
        draftRootURL: URL,
        clipCount: Int,
        subtitleCount: Int,
        originalDuration: Double,
        exportedDuration: Double,
        copiedTemporaryMedia: Bool
    ) {
        self.draftID = draftID
        self.draftName = draftName
        self.draftFolderURL = draftFolderURL
        self.draftRootURL = draftRootURL
        self.clipCount = clipCount
        self.subtitleCount = subtitleCount
        self.originalDuration = originalDuration
        self.exportedDuration = exportedDuration
        self.copiedTemporaryMedia = copiedTemporaryMedia
    }

    public var savedPercentage: Int {
        guard originalDuration > 0.1 else { return 0 }
        let ratio = max(0, min(1, 1.0 - (exportedDuration / originalDuration)))
        return Int((ratio * 100.0).rounded())
    }
}

/// 首页「最近粗剪工程」列表轻量摘要条目
public struct SavedProjectSummary: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let mediaPath: String
    public let mediaDisplayName: String
    public let originalDuration: Double
    public let roughCutDuration: Double
    public let savedPercentage: Int
    public let engineKind: SpeechEngineKind
    public let retakeCutCount: Int
    public let fillerCutCount: Int
    public let updatedAt: Date

    public init(
        id: String,
        mediaPath: String,
        mediaDisplayName: String,
        originalDuration: Double,
        roughCutDuration: Double,
        savedPercentage: Int,
        engineKind: SpeechEngineKind,
        retakeCutCount: Int,
        fillerCutCount: Int,
        updatedAt: Date
    ) {
        self.id = id
        self.mediaPath = mediaPath
        self.mediaDisplayName = mediaDisplayName
        self.originalDuration = originalDuration
        self.roughCutDuration = roughCutDuration
        self.savedPercentage = savedPercentage
        self.engineKind = engineKind
        self.retakeCutCount = retakeCutCount
        self.fillerCutCount = fillerCutCount
        self.updatedAt = updatedAt
    }

    public var mediaURL: URL {
        URL(fileURLWithPath: mediaPath)
    }
}

/// 集中式无感自动保存的完整工程快照（仅 KB 级 JSON，不含临时大体积 WAV）
public struct ProjectSnapshot: Sendable, Equatable, Codable {
    public static let currentSchemaVersion: Int = 1

    public let schemaVersion: Int
    public let id: String
    public let mediaPath: String
    public let mediaFileSize: UInt64
    public let mediaModifiedTimestamp: Double
    public let metadata: MediaMetadata
    public let waveform: WaveformEnvelope
    public let words: [TranscriptWord]
    public let silences: [SilenceGap]
    public let silenceSettings: SilenceSettings
    public let subtitleSettings: SubtitleSettings
    public let autoCleanSettings: AutoCleanSettings
    public let engineKind: SpeechEngineKind
    public let lastPlayheadTime: Double
    public let updatedAt: Date

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        id: String,
        mediaPath: String,
        mediaFileSize: UInt64,
        mediaModifiedTimestamp: Double,
        metadata: MediaMetadata,
        waveform: WaveformEnvelope,
        words: [TranscriptWord],
        silences: [SilenceGap],
        silenceSettings: SilenceSettings,
        subtitleSettings: SubtitleSettings,
        autoCleanSettings: AutoCleanSettings,
        engineKind: SpeechEngineKind,
        lastPlayheadTime: Double,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.mediaPath = mediaPath
        self.mediaFileSize = mediaFileSize
        self.mediaModifiedTimestamp = mediaModifiedTimestamp
        self.metadata = metadata
        self.waveform = waveform
        self.words = words
        self.silences = silences
        self.silenceSettings = silenceSettings
        self.subtitleSettings = subtitleSettings
        self.autoCleanSettings = autoCleanSettings
        self.engineKind = engineKind
        self.lastPlayheadTime = lastPlayheadTime
        self.updatedAt = updatedAt
    }
}

/// 时间格式化辅助
public enum TimecodeFormatter {
    public static func mmss(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalSecs = Int(clamped.rounded(.down))
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    public static func precise(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let mins = Int(clamped) / 60
        let secs = Int(clamped) % 60
        let tenths = Int((clamped - floor(clamped)) * 10)
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }

    public static func srtTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalMillis = Int((clamped * 1000.0).rounded())
        let hours = totalMillis / 3_600_000
        let mins = (totalMillis % 3_600_000) / 60_000
        let secs = (totalMillis % 60_000) / 1000
        let millis = totalMillis % 1000
        return String(format: "%02d:%02d:%02d,%03d", hours, mins, secs, millis)
    }
}
