import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import PaperCutCore

@Suite("PaperCutCore 核心粗剪、边界条件与端到端音视频验证", .serialized)
struct PaperCutCoreTests {
    @Test("静音检测：自动合并微毛刺并按前后缓冲准确计算切点")
    func silenceDetectionWithPaddingAndGlitchSmoothing() {
        var rms = Array(repeating: Float(-15.0), count: 150) // 3.0s
        for idx in 50..<100 {
            rms[idx] = -48.0
        }
        rms[75] = -25.0 // 20ms 单点毛刺，应被平滑吸收而不劈碎静音段

        let peaks = rms.map { $0 > -30 ? Float(0.8) : Float(0.03) }
        let envelope = WaveformEnvelope(binDuration: 0.02, peaks: peaks, rmsDB: rms, totalDuration: 3.0)
        let settings = SilenceSettings(thresholdDB: -35.0, minDuration: 0.45, paddingMs: 100.0, autoCutSilences: true)

        let gaps = SilenceDetector.detect(in: envelope, settings: settings)
        #expect(gaps.count == 1)
        let gap = gaps[0]
        #expect(abs(gap.rawStart - 1.0) < 0.001)
        #expect(abs(gap.rawEnd - 2.0) < 0.001)
        #expect(abs(gap.effectiveStart - 1.10) < 0.001)
        #expect(abs(gap.effectiveEnd - 1.90) < 0.001)
        #expect(gap.isCut == true)
    }

    @Test("时间轴切片与新时间码重映射：软删词 + 静音段联合压缩且零漂移")
    func timelineSplicingAndRemapping() {
        let words = [
            TranscriptWord(text: "大家好，", start: 0.2, end: 1.8, isDeleted: false),
            TranscriptWord(text: "呃说错了，", start: 3.0, end: 4.5, isDeleted: true),
            TranscriptWord(text: "今天讲剪辑。", start: 4.6, end: 6.6, isDeleted: false)
        ]
        let silences = [
            SilenceGap(rawStart: 1.8, rawEnd: 3.0, effectiveStart: 1.9, effectiveEnd: 2.9, isCut: true)
        ]

        let cuts = TimelineSplicer.computeCutRanges(totalDuration: 7.0, words: words, silences: silences)
        #expect(cuts.count == 2)

        let keeps = TimelineSplicer.computeKeepRanges(totalDuration: 7.0, cutRanges: cuts)
        let totalKept = TimelineSplicer.totalKeptDuration(keeps)
        #expect(abs(totalKept - 4.5) < 0.001)

        let mappedW3Start = TimelineSplicer.remapToExportTime(4.6, keepRanges: keeps)
        let mappedW3End = TimelineSplicer.remapToExportTime(6.6, keepRanges: keeps)
        #expect(abs(mappedW3Start - 2.1) < 0.001)
        #expect(abs(mappedW3End - 4.1) < 0.001)
    }

    @Test("宽静音区间内夹存活短词：精确做区间差集劈为词前与词后两段切点而非整段丢弃")
    func wideSilenceContainingShortKeptWordSplitsIntoTwoCuts() {
        let keptWords = [
            TranscriptWord(text: "好", start: 2.4, end: 2.8, isDeleted: false)
        ]
        let wideSilence = [
            SilenceGap(rawStart: 0.9, rawEnd: 5.1, effectiveStart: 1.0, effectiveEnd: 5.0, isCut: true)
        ]

        let cuts = TimelineSplicer.computeCutRanges(totalDuration: 6.0, words: keptWords, silences: wideSilence)
        #expect(cuts.count == 2)
        #expect(abs(cuts[0].start - 1.0) < 0.001)
        #expect(abs(cuts[0].end - 2.4) < 0.001)
        #expect(abs(cuts[1].start - 2.8) < 0.001)
        #expect(abs(cuts[1].end - 5.0) < 0.001)
    }

    @Test("跨软删口误词的连续句子：按粗剪后新时间差判断停顿，绝不把一句话硬劈成两条碎字幕")
    func continuousSentenceAcrossDeletedFillerDoesNotSplitSubtitle() {
        let words = [
            TranscriptWord(text: "今天", start: 0.0, end: 0.4, isDeleted: false),
            TranscriptWord(text: "我们", start: 0.4, end: 0.8, isDeleted: false),
            TranscriptWord(text: "呃那个就是", start: 0.85, end: 2.45, isDeleted: true), // 原片跨度 1.6s
            TranscriptWord(text: "讲剪辑。", start: 2.50, end: 3.30, isDeleted: false)
        ]

        let cuts = TimelineSplicer.computeCutRanges(totalDuration: 4.0, words: words, silences: [])
        let keeps = TimelineSplicer.computeKeepRanges(totalDuration: 4.0, cutRanges: cuts)
        let cues = SubtitleFormatter.buildCues(
            words: words,
            keepRanges: keeps,
            settings: SubtitleSettings(punctuationPolicy: .stripTrailingCommaPeriod, maxCharsPerLine: 18)
        )

        // 成片中「我们」与「讲剪辑」间隔仅 0.1s (<0.42s)，必须合并为同一条连贯字幕
        #expect(cues.count == 1)
        #expect(cues[0].text == "今天我们讲剪辑")
        #expect(abs(cues[0].start - 0.0) < 0.001)
        #expect(abs(cues[0].end - 1.70) < 0.01) // 0.8 + 0.05(未切缝隙) + 0.85 = 1.70s
    }

    @Test("中英文与数字混排：保留英文词间空格（Mac App 绝不粘连为 MacApp）且保留 3.0 小数点")
    func mixedChineseEnglishLatinSpacingAndDecimalPreservation() {
        let split = AppleSpeechTranscriber.splitIntoNaturalTokens("用 SwiftUI 开发 Mac App 3.0 版本。")
        #expect(split.contains("3.0"))

        var words: [TranscriptWord] = []
        var t = 0.0
        for tok in split {
            words.append(TranscriptWord(text: tok, start: t, end: t + 0.25))
            t += 0.25
        }

        let keeps = [TimeIntervalRange(start: 0, end: 5.0)]
        let cues = SubtitleFormatter.buildCues(
            words: words,
            keepRanges: keeps,
            settings: SubtitleSettings(punctuationPolicy: .stripTrailingCommaPeriod, maxCharsPerLine: 22)
        )

        #expect(cues.count == 1)
        #expect(cues[0].text.contains("Mac App 3.0"))
        #expect(!cues[0].text.contains("MacApp"))

        // 即使切换为彻底去标点，版本号 3.0 中的小数点也必须保留
        let strippedAll = SubtitleFormatter.applyPunctuationPolicy("发布 Mac App 3.0，超快！", policy: .stripAll)
        #expect(strippedAll == "发布 Mac App 3.0 超快")
    }

    @Test("字幕断句与短视频标点规则：去句末逗号句号但保留问号感叹号，并消除单字孤尾")
    func subtitleFormattingAndPunctuationPolicy() {
        let words = [
            TranscriptWord(text: "大家", start: 0.0, end: 0.4),
            TranscriptWord(text: "好，", start: 0.4, end: 0.8),
            TranscriptWord(text: "口误废话，", start: 1.0, end: 2.0, isDeleted: true),
            TranscriptWord(text: "真的很快吗？", start: 2.5, end: 3.6),
            TranscriptWord(text: "太爽了！", start: 3.7, end: 4.5),
            TranscriptWord(text: "今天就到这。", start: 4.6, end: 5.8)
        ]
        let cuts = TimelineSplicer.computeCutRanges(totalDuration: 6.0, words: words, silences: [])
        let keeps = TimelineSplicer.computeKeepRanges(totalDuration: 6.0, cutRanges: cuts)
        let settings = SubtitleSettings(punctuationPolicy: .stripTrailingCommaPeriod, maxCharsPerLine: 12)

        let cues = SubtitleFormatter.buildCues(words: words, keepRanges: keeps, settings: settings)
        #expect(cues[0].text == "大家好")
        #expect(cues.contains { $0.text.hasSuffix("？") })
        #expect(cues.contains { $0.text.hasSuffix("！") })
        #expect(cues.last?.text == "今天就到这")

        let srt = SubtitleFormatter.serializeSRT(cues)
        #expect(!srt.contains("口误废话"))
        #expect(abs(cues[1].start - 1.5) < 0.001)
    }

    @Test("O(log N) 二分查找：3000 词长口播播放头跳过与高亮精准匹配")
    func binarySearchLookupAcrossLargeTimeline() {
        var words: [TranscriptWord] = []
        var cuts: [TimeIntervalRange] = []
        for idx in 0..<3000 {
            let s = Double(idx) * 0.5
            words.append(TranscriptWord(text: "词\(idx)", start: s, end: s + 0.35))
            if idx % 10 == 5 {
                cuts.append(TimeIntervalRange(start: s, end: s + 0.35))
            }
        }

        // 第 55 号词起点 27.5s 处于 cutRange [27.5, 27.85]
        let skipTarget = TimelineSplicer.skipTargetIfInCut(currentTime: 27.6, cutRanges: cuts)
        #expect(skipTarget != nil)
        #expect(abs((skipTarget ?? 0) - 27.85) < 0.001)
        #expect(TimelineSplicer.skipTargetIfInCut(currentTime: 10.1, cutRanges: cuts) == nil)

        let hitID = TimelineSplicer.findActiveWordID(at: 100.1, in: words)
        #expect(hitID == words[200].id)
    }

    @Test("文件拖入校验、只读权限人话映射与零临时目录残留")
    func fileValidationHumanizedErrorsAndTempCleanup() throws {
        let tempRoot = FileManager.default.temporaryDirectory
        let folderURL = tempRoot.appendingPathComponent("PaperCutFolderDropCheck_\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        // 1. 拖入文件夹拦截
        #expect(throws: PaperCutDomainError.cannotImportDirectory) {
            try AudioWaveformExtractor.validateMediaFileURL(folderURL)
        }
        let dirErr = ErrorHumanizer.map(PaperCutDomainError.cannotImportDirectory, context: .mediaImport)
        #expect(dirErr.title.contains("文件夹"))

        // 2. 拖入不支持的图片文件拦截
        let fakePNG = folderURL.appendingPathComponent("cover.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fakePNG)
        #expect(throws: PaperCutDomainError.unsupportedFileType("png")) {
            try AudioWaveformExtractor.validateMediaFileURL(fakePNG)
        }

        // 3. 只读权限与磁盘满人话映射
        let permDenied = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        let mappedPerm = ErrorHumanizer.map(permDenied, context: .export)
        #expect(mappedPerm.title.contains("权限"))
        #expect(mappedPerm.actionKind == .retryExport)

        let diskFull = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        #expect(ErrorHumanizer.map(diskFull, context: .export).title.contains("空间不足"))

        // 4. 零残留清理：同时清掉 SessionTemp 与 DemoSample
        try FileManager.default.createDirectory(at: AudioWaveformExtractor.sessionTempDirectory(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: DemoSampleGenerator.demoTempDirectory(), withIntermediateDirectories: true)
        AudioWaveformExtractor.cleanupTemporaryFiles()
        #expect(!FileManager.default.fileExists(atPath: AudioWaveformExtractor.sessionTempDirectory().path))
        #expect(!FileManager.default.fileExists(atPath: DemoSampleGenerator.demoTempDirectory().path))
    }

    @Test("真实横屏端到端媒体链路：生成测试口播 MP4 → 抽音轨与波形 → 检出静音 → VideoToolbox 导出成片与对齐 SRT")
    func endToEndMediaAndHardwareExportPipeline() async throws {
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("PaperCutE2ETestOut", isDirectory: true)
        try? FileManager.default.removeItem(at: outDir)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: outDir)
            AudioWaveformExtractor.cleanupTemporaryFiles()
        }

        let sampleMP4 = try await DemoSampleGenerator.generateSampleVideo()
        #expect(FileManager.default.fileExists(atPath: sampleMP4.path))

        let payload = try await AudioWaveformExtractor.extract(from: sampleMP4)
        #expect(payload.metadata.hasVideoTrack == true)
        #expect(payload.metadata.isVertical == false)
        #expect(payload.metadata.duration > 6.0)
        #expect(!payload.waveform.peaks.isEmpty)

        let gaps = SilenceDetector.detect(in: payload.waveform, settings: SilenceSettings())
        #expect(gaps.count >= 2)

        let mockWords = [
            TranscriptWord(text: "大家好，今天分享一个剪辑提效技巧。", start: 0.45, end: 3.5, isDeleted: false),
            TranscriptWord(text: "平时剪口播，呃不对重说一遍。", start: 4.8, end: 7.4, isDeleted: true),
            TranscriptWord(text: "平时剪口播最费时间的，其实是听气口。", start: 8.8, end: 12.2, isDeleted: false)
        ]
        let cuts = TimelineSplicer.computeCutRanges(
            totalDuration: payload.metadata.duration,
            words: mockWords,
            silences: gaps
        )
        let keeps = TimelineSplicer.computeKeepRanges(totalDuration: payload.metadata.duration, cutRanges: cuts)
        let cues = SubtitleFormatter.buildCues(
            words: mockWords,
            keepRanges: keeps,
            settings: SubtitleSettings(punctuationPolicy: .stripTrailingCommaPeriod, maxCharsPerLine: 18)
        )

        let artifacts = try await RoughCutExporter.export(
            sourceURL: sampleMP4,
            metadata: payload.metadata,
            keepRanges: keeps,
            cues: cues,
            customOutputDirectory: outDir,
            onProgress: { _ in }
        )

        #expect(FileManager.default.fileExists(atPath: artifacts.videoURL.path))
        #expect(FileManager.default.fileExists(atPath: artifacts.srtURL.path))
        #expect(artifacts.savedPercentage >= 18)
    }

    @Test("全局查找替换边界：不区分大小写、跨 token 合并时间码、替换为空串自动转为软删口癖")
    func findAndReplaceEdgeCases() {
        let source = [
            TranscriptWord(text: "那个", start: 0.0, end: 0.4),
            TranscriptWord(text: "用", start: 0.5, end: 0.7),
            TranscriptWord(text: "swiftui", start: 0.7, end: 1.2),
            TranscriptWord(text: "写", start: 1.2, end: 1.4),
            TranscriptWord(text: "Mac", start: 1.5, end: 1.8),
            TranscriptWord(text: "App", start: 1.85, end: 2.2)
        ]

        // 1. 替换为空串 -> 自动标记软删除而非残留空白按钮
        let fillerRemoved = TranscriptReplacer.replaceAll(in: source, find: "那个", replace: "")
        #expect(fillerRemoved.hitCount == 1)
        #expect(fillerRemoved.updatedWords[0].isDeleted == true)
        #expect(fillerRemoved.updatedWords[0].text == "那个")

        // 2. 大小写不敏感替换
        let caseFixed = TranscriptReplacer.replaceAll(in: fillerRemoved.updatedWords, find: "SwiftUI", replace: "SwiftUI 6")
        #expect(caseFixed.hitCount == 1)
        #expect(caseFixed.updatedWords[2].text == "SwiftUI 6")

        // 3. 跨相邻词中英短语替换并合并起止时间码
        let phraseMerged = TranscriptReplacer.replaceAll(in: caseFixed.updatedWords, find: "mac app", replace: "macOS原生应用")
        #expect(phraseMerged.hitCount == 1)
        #expect(phraseMerged.updatedWords.count == 5)
        let mergedToken = phraseMerged.updatedWords.last!
        #expect(mergedToken.text == "macOS原生应用")
        #expect(abs(mergedToken.start - 1.5) < 0.001)
        #expect(abs(mergedToken.end - 2.2) < 0.001)
    }

    @Test("竖屏 9:16 旋转元数据（preferredTransform 90°）视频：导入识别与硬件重编码导出均严格保持竖屏比例不变形")
    func portraitRotated9x16VideoExportPreservesVerticalOrientation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PaperCutPortraitTest_\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            AudioWaveformExtractor.cleanupTemporaryFiles()
        }

        // 用 AVAssetWriter 构造真实 iPhone 风格竖屏 MOV：底层编码帧为 640x360 横向缓冲，挂载 90° 旋转 preferredTransform -> 显示为 360x640 竖屏
        let portraitSourceURL = dir.appendingPathComponent("iphone_portrait_9x16.mov")
        try makeRotatedPortraitSampleMOV(at: portraitSourceURL)

        let extracted = try await AudioWaveformExtractor.extract(from: portraitSourceURL)
        #expect(extracted.metadata.isVertical == true)
        #expect(abs(extracted.metadata.naturalSize.width - 360) < 2)
        #expect(abs(extracted.metadata.naturalSize.height - 640) < 2)
        #expect(SubtitleSettings.recommendedMaxChars(isVertical: extracted.metadata.isVertical) == 12)

        let keeps = [TimeIntervalRange(start: 0.1, end: 1.1)]
        let cues = [SubtitleCue(id: 1, start: 0, end: 0.9, sourceStart: 0.1, sourceEnd: 1.0, text: "竖屏口播不拉伸")]

        let artifacts = try await RoughCutExporter.export(
            sourceURL: portraitSourceURL,
            metadata: extracted.metadata,
            keepRanges: keeps,
            cues: cues,
            customOutputDirectory: dir,
            onProgress: { _ in }
        )

        let exportedCheck = try await AudioWaveformExtractor.extract(from: artifacts.videoURL)
        #expect(exportedCheck.metadata.isVertical == true)
        #expect(exportedCheck.metadata.naturalSize.height > exportedCheck.metadata.naturalSize.width)
    }

    // MARK: - 构造 90° 旋转元数据竖屏测试 MOV（640x360 buffer + 90° transform = 360x640 portrait）

    private func makeRotatedPortraitSampleMOV(at url: URL) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 640,
            AVVideoHeightKey: 360
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        // 标准 iPhone 竖拍 90° 顺时针旋转矩阵：(x,y) -> (360 - y, x)
        videoInput.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
                kCVPixelBufferWidthKey as String: 640,
                kCVPixelBufferHeightKey as String: 360
            ]
        )

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)

        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else {
            throw writer.error ?? PaperCutDomainError.exportFailed(reason: "writer start failed")
        }
        writer.startSession(atSourceTime: .zero)

        // 写入 36 帧（1.2s @ 30fps）
        for frame in 0..<36 {
            while !videoInput.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.002)
            }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32ARGB, nil, &pb)
            if let pb {
                let pts = CMTime(value: CMTimeValue(frame), timescale: 30)
                adaptor.append(pb, withPresentationTime: pts)
            }
        }
        videoInput.markAsFinished()

        // 写入 1.2s 单声道音频帧
        let totalSamples = 16_000 * 12 / 10
        let pcmData = [Int16](repeating: 1200, count: totalSamples)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        if let formatDesc {
            var blockBuf: CMBlockBuffer?
            let byteLen = totalSamples * 2
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteLen,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteLen,
                flags: 0,
                blockBufferOut: &blockBuf
            )
            if let blockBuf {
                pcmData.withUnsafeBytes { rawBuf in
                    if let base = rawBuf.baseAddress {
                        _ = CMBlockBufferReplaceDataBytes(
                            with: base,
                            blockBuffer: blockBuf,
                            offsetIntoDestination: 0,
                            dataLength: byteLen
                        )
                    }
                }
                var sampleBuf: CMSampleBuffer?
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    allocator: kCFAllocatorDefault,
                    dataBuffer: blockBuf,
                    formatDescription: formatDesc,
                    sampleCount: totalSamples,
                    presentationTimeStamp: .zero,
                    packetDescriptions: nil,
                    sampleBufferOut: &sampleBuf
                )
                if let sampleBuf {
                    while !audioInput.isReadyForMoreMediaData {
                        Thread.sleep(forTimeInterval: 0.002)
                    }
                    audioInput.append(sampleBuf)
                }
            }
        }
        audioInput.markAsFinished()

        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
    }

    @Test("剪映无损草稿直达：globalSetting 解析、防重名序号、主轨切片+防重叠原生字幕轨及临时样片自动落盘")
    func jianyingNonDestructiveDraftGenerationAndRootMetaSync() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("PaperCutJianyingTest_\(UUID().uuidString.prefix(6))", isDirectory: true)
        let draftRoot = sandbox.appendingPathComponent("com.lveditor.draft", isDirectory: true)
        try fm.createDirectory(at: draftRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        // 1. 验证剪映 globalSetting INI currentCustomDraftPath 解析
        let fakeGlobalSetting = sandbox.appendingPathComponent("globalSetting")
        try "[General]\ncurrentCustomDraftPath=\(draftRoot.path)\nfpsNumerator=30\n"
            .write(to: fakeGlobalSetting, atomically: true, encoding: .utf8)
        let parsedRoot = JianyingDraftExporter.parseCurrentCustomDraftPath(fromGlobalSettingAt: fakeGlobalSetting)
        #expect(parsedRoot?.standardizedFileURL == draftRoot.standardizedFileURL)

        // 2. 预置一条已有剪映草稿索引，确保写入新草稿不会冲掉用户老草稿
        let existingRootMeta: [String: Any] = [
            "all_draft_store": [
                [
                    "draft_fold_path": draftRoot.appendingPathComponent("老草稿").path,
                    "draft_id": "OLD-DRAFT-ID",
                    "draft_name": "老草稿",
                    "tm_duration": 10_000_000
                ]
            ],
            "draft_ids": 5,
            "root_path": draftRoot.path
        ]
        let existingRootData = try JSONSerialization.data(withJSONObject: existingRootMeta)
        try existingRootData.write(to: draftRoot.appendingPathComponent("root_meta_info.json"))

        // 3. 位于临时目录的素材（模拟内置 14 秒演示样片）-> 应自动拷入草稿 Resources 目录防丢失
        let tempVideoURL = sandbox.appendingPathComponent("口播样片.mp4")
        try Data("fake-mp4-bytes".utf8).write(to: tempVideoURL)

        let meta = MediaMetadata(
            url: tempVideoURL,
            duration: 12.0,
            naturalSize: CGSize(width: 1080, height: 1920),
            frameRate: 30.0,
            hasVideoTrack: true,
            hasAudioTrack: true
        )
        let keeps = [
            TimeIntervalRange(start: 0.40, end: 3.40), // 3.0s
            TimeIntervalRange(start: 6.00, end: 10.00) // 4.0s -> 合计 7.0s
        ]
        // 故意构造微秒边界紧邻/轻微重叠的两条字幕，验证导出器会自动消重不重叠
        let cues = [
            SubtitleCue(id: 1, start: 0.0, end: 3.005, sourceStart: 0.4, sourceEnd: 3.4, text: "第一句竖屏口播"),
            SubtitleCue(id: 2, start: 3.000, end: 6.800, sourceStart: 6.0, sourceEnd: 9.8, text: "第二句无缝衔接！")
        ]

        let first = try JianyingDraftExporter.exportDraft(
            sourceURL: tempVideoURL,
            metadata: meta,
            keepRanges: keeps,
            cues: cues,
            draftRootURL: draftRoot
        )
        #expect(first.draftName == "口播样片_纸剪")
        #expect(first.clipCount == 2)
        #expect(first.subtitleCount == 2)
        #expect(first.copiedTemporaryMedia == true)
        #expect(abs(first.exportedDuration - 7.0) < 0.001)
        #expect(fm.fileExists(atPath: first.draftFolderURL.appendingPathComponent("Resources/口播样片.mp4").path))

        // 4. 校验生成的 draft_info.json 结构：双轨（video + text）、时间轴无间隙无重叠
        let draftInfoData = try Data(contentsOf: first.draftFolderURL.appendingPathComponent("draft_info.json"))
        let draftJSON = try #require(try JSONSerialization.jsonObject(with: draftInfoData) as? [String: Any])
        #expect((draftJSON["duration"] as? Int64) == 7_000_000)

        let tracks = try #require(draftJSON["tracks"] as? [[String: Any]])
        #expect(tracks.count == 2)
        #expect(tracks[0]["type"] as? String == "video")
        #expect(tracks[1]["type"] as? String == "text")

        let textSegs = try #require(tracks[1]["segments"] as? [[String: Any]])
        #expect(textSegs.count == 2)
        let t0 = try #require(textSegs[0]["target_timerange"] as? [String: Int64])
        let t1 = try #require(textSegs[1]["target_timerange"] as? [String: Int64])
        #expect((t0["start"] ?? 0) + (t0["duration"] ?? 0) <= (t1["start"] ?? 0))

        // 5. 第二次再次一键导入同一素材 -> 免弹窗自动生成 _2 且保留老草稿索引
        let second = try JianyingDraftExporter.exportDraft(
            sourceURL: tempVideoURL,
            metadata: meta,
            keepRanges: keeps,
            cues: cues,
            draftRootURL: draftRoot
        )
        #expect(second.draftName == "口播样片_纸剪_2")

        let rootAfterData = try Data(contentsOf: draftRoot.appendingPathComponent("root_meta_info.json"))
        let rootAfter = try #require(try JSONSerialization.jsonObject(with: rootAfterData) as? [String: Any])
        let storeList = try #require(rootAfter["all_draft_store"] as? [[String: Any]])
        #expect(storeList.count == 3)
        #expect(storeList[0]["draft_name"] as? String == "口播样片_纸剪_2")
        #expect(storeList[1]["draft_name"] as? String == "口播样片_纸剪")
        #expect(storeList[2]["draft_name"] as? String == "老草稿")

        // 6. 验证 15ms 微型音频淡化已写入剪映草稿 materials.audio_fades
        let materials = try #require(draftJSON["materials"] as? [String: Any])
        let audioFades = try #require(materials["audio_fades"] as? [[String: Any]])
        #expect(audioFades.count == 2)
        #expect((audioFades[0]["fade_in_duration"] as? Int64) == 15_000)
    }

    @Test("NG 重说句与口癖识别：精准标删前遍 NG 与口癖、严守排比句保护锁且独立开关不伤手动删词")
    func fillerAndRetakeDetectionWithParallelismGuard() {
        let rawWords: [TranscriptWord] = [
            // 半句卡壳前缀重启 -> 应标删为 .retakeNG
            TranscriptWord(text: "今天给大家分享三个", start: 0.2, end: 1.5),
            TranscriptWord(text: "今天给大家分享三个提效方法。", start: 2.0, end: 4.1),
            // 排比句列举 -> 严禁误标删！
            TranscriptWord(text: "第一点是去气口很稳，", start: 4.5, end: 6.1),
            TranscriptWord(text: "第二点是改字幕很快。", start: 6.5, end: 8.1),
            // 独立口癖词 + 句末正常「啊」防误伤
            TranscriptWord(text: "呃", start: 8.6, end: 8.9),
            TranscriptWord(text: "那个", start: 9.0, end: 9.3),
            TranscriptWord(text: "真的很爽啊！", start: 9.4, end: 10.5),
            // 用户原本已手动删掉的一句
            TranscriptWord(text: "手动删掉的废话", start: 10.8, end: 11.6, isDeleted: true, deletionReason: .manual)
        ]

        var settings = AutoCleanSettings(autoCutRetakes: true, autoCutFillers: true)
        let detected = FillerAndRetakeDetector.detectAndApply(in: rawWords, settings: settings)

        #expect(detected[0].isDeleted == true)
        #expect(detected[0].deletionReason == .retakeNG)
        #expect(detected[1].isDeleted == false)

        // 排比句第一点/第二点均必须完好保留
        #expect(detected[2].isDeleted == false)
        #expect(detected[3].isDeleted == false)

        // 独立「呃」「那个」标为口癖，句内「真的很爽啊！」完好保留
        #expect(detected[4].isDeleted == true && detected[4].deletionReason == .filler)
        #expect(detected[5].isDeleted == true && detected[5].deletionReason == .filler)
        #expect(detected[6].isDeleted == false)

        // 关闭自动切 NG：仅恢复 .retakeNG，绝不恢复用户 .manual 删词与 .filler 口癖
        settings.autoCutRetakes = false
        let toggled = FillerAndRetakeDetector.applyToggleStates(in: detected, settings: settings)
        #expect(toggled[0].isDeleted == false)
        #expect(toggled[4].isDeleted == true)
        #expect(toggled[7].isDeleted == true && toggled[7].deletionReason == .manual)
    }

    @Test("⌥Return 强制字幕断句符 ↵ 与删词首尾 35ms 防吞辅音微缓冲")
    func manualLineBreakAndWordCutMicroPadding() {
        let words = [
            TranscriptWord(text: "这句", start: 0.0, end: 0.5, manualLineBreakAfter: true),
            TranscriptWord(text: "强制换行", start: 0.5, end: 1.2),
            TranscriptWord(text: "口误词段", start: 1.2, end: 2.0, isDeleted: true),
            TranscriptWord(text: "紧贴后文", start: 2.0, end: 2.8)
        ]

        let cuts = TimelineSplicer.computeCutRanges(
            totalDuration: 3.0,
            words: words,
            silences: [],
            wordCutPaddingMs: 35.0
        )
        #expect(cuts.count == 1)
        // 零间隙接缝处自动向内退让 35ms 保护相邻存活词起尾音
        #expect(cuts[0].start > 1.23 && cuts[0].start < 1.24)
        #expect(cuts[0].end > 1.96 && cuts[0].end < 1.97)

        let keeps = TimelineSplicer.computeKeepRanges(totalDuration: 3.0, cutRanges: cuts)
        let cues = SubtitleFormatter.buildCues(
            words: words,
            keepRanges: keeps,
            settings: SubtitleSettings(punctuationPolicy: .stripTrailingCommaPeriod, maxCharsPerLine: 20)
        )
        // 虽然总字数远小于 20 字，但因首词挂了 manualLineBreakAfter，必须拆成独立字幕
        #expect(cues.count >= 2)
        #expect(cues[0].text == "这句")
        #expect(cues[1].text.hasPrefix("强制换行"))
    }

    @Test("集中式无感自动保存快照：非临时素材指纹生成、0 秒无损还原与原片变更失效")
    func projectPersistenceRoundTripAndInvalidation() throws {
        let fm = FileManager.default
        // 使用用户缓存目录下的临时测试子夹（非 /tmp），确保 mediaIdentity 视为持久素材后立即清理
        let cachesBase = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let testBox = cachesBase.appendingPathComponent("PaperCutPersistTest_\(UUID().uuidString.prefix(8))", isDirectory: true)
        let projectsRoot = testBox.appendingPathComponent("Projects", isDirectory: true)
        try fm.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: testBox) }

        let fakeMedia = testBox.appendingPathComponent("episode_01.mp4")
        try Data("video-content-v1".utf8).write(to: fakeMedia)

        let identity = try #require(ProjectPersistenceService.mediaIdentity(for: fakeMedia))
        let meta = MediaMetadata(
            url: fakeMedia,
            duration: 15.0,
            naturalSize: CGSize(width: 1920, height: 1080),
            frameRate: 30,
            hasVideoTrack: true,
            hasAudioTrack: true
        )
        let wf = WaveformEnvelope(binDuration: 0.02, peaks: [0.2, 0.8], rmsDB: [-40, -12], totalDuration: 15.0)
        let words = [
            TranscriptWord(text: "测试保存", start: 0.2, end: 1.0, manualLineBreakAfter: true),
            TranscriptWord(text: "呃", start: 1.1, end: 1.4, isDeleted: true, deletionReason: .filler)
        ]

        let snapshot = ProjectSnapshot(
            id: identity.id,
            mediaPath: fakeMedia.standardizedFileURL.path,
            mediaFileSize: identity.size,
            mediaModifiedTimestamp: identity.modifiedTimestamp,
            metadata: meta,
            waveform: wf,
            words: words,
            silences: [],
            silenceSettings: SilenceSettings(),
            subtitleSettings: SubtitleSettings(),
            autoCleanSettings: AutoCleanSettings(),
            engineKind: .senseVoice,
            lastPlayheadTime: 4.2
        )

        try ProjectPersistenceService.saveSnapshot(
            snapshot,
            roughCutDuration: 14.7,
            savedPercentage: 2,
            rootDirectory: projectsRoot
        )

        let loaded = try #require(ProjectPersistenceService.loadSnapshot(forMediaURL: fakeMedia, rootDirectory: projectsRoot))
        #expect(loaded.words.count == 2)
        #expect(loaded.words[0].manualLineBreakAfter == true)
        #expect(loaded.words[1].deletionReason == .filler)
        #expect(loaded.engineKind == .senseVoice)
        #expect(abs(loaded.lastPlayheadTime - 4.2) < 0.001)

        let recents = ProjectPersistenceService.listRecentProjects(rootDirectory: projectsRoot)
        #expect(recents.count == 1)
        #expect(recents[0].mediaDisplayName == "episode_01.mp4")

        // 原视频文件字节变更后，旧快照应自动判定失效
        try Data("video-content-v2-modified-longer".utf8).write(to: fakeMedia)
        #expect(ProjectPersistenceService.loadSnapshot(forMediaURL: fakeMedia, rootDirectory: projectsRoot) == nil)
    }

    @Test("外置盘 SenseVoice 真机端到端推理：准确识别「重说一遍」并自动联动 NG 重说句标删")
    func externalSenseVoiceEndToEndInferenceAndRetakeCut() async throws {
        guard ExternalModelManager.isEngineReady(.senseVoice) else {
            return
        }
        defer { AudioWaveformExtractor.cleanupTemporaryFiles() }

        let sampleMP4 = try await DemoSampleGenerator.generateSampleVideo()
        let extracted = try await AudioWaveformExtractor.extract(from: sampleMP4)
        let transcriber = SpeechTranscriberFactory.make(for: .senseVoice)

        let rawWords = try await transcriber.transcribe(
            audioURL: extracted.mono16kWAVURL,
            totalDuration: extracted.metadata.duration,
            onProgress: { _ in }
        )
        #expect(!rawWords.isEmpty)

        let fullTranscript = rawWords.map(\.text).joined()
        // 验证 SenseVoice 准确识别出「不对 / 重说」而非原生引擎误识的「众说」
        #expect(fullTranscript.contains("不对") || fullTranscript.contains("重说"))

        let cleaned = FillerAndRetakeDetector.detectAndApply(in: rawWords, settings: AutoCleanSettings())
        let ngWords = cleaned.filter { $0.deletionReason == .retakeNG && $0.isDeleted }
        #expect(!ngWords.isEmpty)
    }
}
