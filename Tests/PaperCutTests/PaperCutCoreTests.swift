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

        // 6. 验证 15ms 微型音频淡化已写入剪映草稿 materials.audio_fades（首段不淡入、末段不淡出，内部切点 15ms 交叉微淡化）
        let materials = try #require(draftJSON["materials"] as? [String: Any])
        let audioFades = try #require(materials["audio_fades"] as? [[String: Any]])
        #expect(audioFades.count == 2)
        #expect((audioFades[0]["fade_in_duration"] as? Int64) == 0)
        #expect((audioFades[0]["fade_out_duration"] as? Int64) == 15_000)
        #expect((audioFades[1]["fade_in_duration"] as? Int64) == 15_000)
        #expect((audioFades[1]["fade_out_duration"] as? Int64) == 0)
        #expect(fm.fileExists(atPath: draftRoot.appendingPathComponent("root_meta_info.papercut.bak").path))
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

    // MARK: - 全面体检专项回归测试（P0 / P1 核心与边界防线）

    @Test("剪映草稿索引损坏保护：损坏 root_meta_info.json 拒绝静默覆盖，且 registerInRootMeta=false 不触碰索引")
    func jianyingRootMetaCorruptionRefusesOverwriteAndRespectsRegisterFlag() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("PaperCutCorruptMeta_\(UUID().uuidString.prefix(6))", isDirectory: true)
        let draftRoot = sandbox.appendingPathComponent("com.lveditor.draft", isDirectory: true)
        try fm.createDirectory(at: draftRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let corruptURL = draftRoot.appendingPathComponent("root_meta_info.json")
        try Data("{not-valid-json".utf8).write(to: corruptURL)

        let mediaURL = sandbox.appendingPathComponent("clip.mp4")
        try Data("fake-mp4".utf8).write(to: mediaURL)
        let meta = MediaMetadata(url: mediaURL, duration: 5.0, naturalSize: CGSize(width: 1920, height: 1080), frameRate: 30, hasVideoTrack: true, hasAudioTrack: true)
        let keeps = [TimeIntervalRange(start: 0.0, end: 4.0)]

        // 1. registerInRootMeta: true 遇到损坏索引必须抛错，绝不静默清空旧索引
        #expect(throws: Error.self) {
            _ = try JianyingDraftExporter.exportDraft(
                sourceURL: mediaURL,
                metadata: meta,
                keepRanges: keeps,
                cues: [],
                draftRootURL: draftRoot,
                registerInRootMeta: true
            )
        }
        #expect(try String(contentsOf: corruptURL, encoding: .utf8) == "{not-valid-json")

        // 2. registerInRootMeta: false 允许安全写入独立草稿目录且不修改损坏的 root_meta_info.json
        let safeResult = try JianyingDraftExporter.exportDraft(
            sourceURL: mediaURL,
            metadata: meta,
            keepRanges: keeps,
            cues: [],
            draftRootURL: draftRoot,
            registerInRootMeta: false
        )
        #expect(fm.fileExists(atPath: safeResult.draftFolderURL.appendingPathComponent("draft_info.json").path))
        #expect(try String(contentsOf: corruptURL, encoding: .utf8) == "{not-valid-json")
    }

    @Test("剪映纯音频草稿导出：使用 music 材质与 audio 轨道，并对异常 FPS 安全兜底")
    func jianyingAudioOnlyDraftUsesMusicMaterialAndClampsInvalidFPS() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("PaperCutAudioDraft_\(UUID().uuidString.prefix(6))", isDirectory: true)
        let draftRoot = sandbox.appendingPathComponent("com.lveditor.draft", isDirectory: true)
        try fm.createDirectory(at: draftRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let audioURL = sandbox.appendingPathComponent("podcast.m4a")
        try Data("fake-audio".utf8).write(to: audioURL)
        let meta = MediaMetadata(url: audioURL, duration: 8.0, naturalSize: .zero, frameRate: .nan, hasVideoTrack: false, hasAudioTrack: true)
        let keeps = [TimeIntervalRange(start: 0.5, end: 4.5)]

        let artifacts = try JianyingDraftExporter.exportDraft(
            sourceURL: audioURL,
            metadata: meta,
            keepRanges: keeps,
            cues: [],
            draftRootURL: draftRoot
        )
        let infoData = try Data(contentsOf: artifacts.draftFolderURL.appendingPathComponent("draft_info.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: infoData) as? [String: Any])
        #expect((json["fps"] as? Double) == 30.0)

        let tracks = try #require(json["tracks"] as? [[String: Any]])
        #expect(tracks.first?["type"] as? String == "audio")

        let materials = try #require(json["materials"] as? [String: Any])
        let audios = try #require(materials["audios"] as? [[String: Any]])
        #expect(audios.count == 1)
        #expect(audios[0]["type"] as? String == "music")
    }

    @Test("SubprocessRunner 异步取消：任务取消立即终止子进程并抛出 CancellationError")
    func subprocessRunnerCancellationTerminatesCleanly() async throws {
        let start = Date()
        let task = Task {
            try await SubprocessRunner.run(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["15"])
        }
        try await Task.sleep(for: .milliseconds(120))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = Date().timeIntervalSince(start)
            #expect(elapsed < 3.0)
        }
    }

    @Test("时间轴单调前缀最大值二分跳过与短存活词防吞保护")
    func timelineSplicerMonotonicSkipAndShortWordProtection() {
        // 嵌套重叠切除区：[0, 10] 吞没 [2, 3]，在 t=5.0 仍必须正确跳至 10.0
        let overlappingCuts = [
            TimeIntervalRange(start: 0.0, end: 10.0),
            TimeIntervalRange(start: 2.0, end: 3.0),
            TimeIntervalRange(start: 12.0, end: 15.0)
        ]
        let skip = TimelineSplicer.skipTargetIfInCut(currentTime: 5.0, cutRanges: overlappingCuts)
        #expect(skip != nil && abs((skip ?? 0) - 10.0) < 0.001)

        // 25ms 存活短词两侧紧邻切除区：保护该短词不被 30ms 合并阈值或 <35ms 过滤误删
        let shortWord = TranscriptWord(text: "对", start: 1.000, end: 1.025, isDeleted: false)
        let cuts = [
            TimeIntervalRange(start: 0.500, end: 1.000),
            TimeIntervalRange(start: 1.025, end: 1.500)
        ]
        let keeps = TimelineSplicer.computeKeepRanges(totalDuration: 2.0, cutRanges: cuts, protectedWords: [shortWord])
        let hasProtectedSlice = keeps.contains { $0.start <= 1.001 && $0.end >= 1.024 }
        #expect(hasProtectedSlice == true)
    }

    @Test("ExportTimeMapper O(log K) 与线性重映射完全一致")
    func exportTimeMapperMatchesLinearRemap() {
        var keeps: [TimeIntervalRange] = []
        for idx in 0..<120 {
            let s = Double(idx) * 2.0
            keeps.append(TimeIntervalRange(start: s, end: s + 1.35))
        }
        let mapper = TimelineSplicer.ExportTimeMapper(keepRanges: keeps)
        #expect(abs(mapper.totalDuration - TimelineSplicer.totalKeptDuration(keeps)) < 0.0001)

        for probe in [0.0, 0.5, 1.35, 1.8, 40.2, 121.1, 239.3, 300.0] {
            let fast = mapper.map(probe)
            let slow = TimelineSplicer.remapToExportTime(probe, keepRanges: keeps)
            #expect(abs(fast - slow) < 0.0001)
        }
    }

    @Test("手稿段落构建：严格弱序防崩溃且段落 ID 锚定首个词 UUID")
    func manuscriptParagraphStrictOrderingAndWordAnchoredID() {
        let w1 = TranscriptWord(text: "第一句", start: 1.0, end: 1.5)
        let w2 = TranscriptWord(text: "第二句", start: 1.5, end: 2.0)
        // 故意塞入与首词起止完全同时间戳的静音，验证排序器满足严格弱序且段落 ID 锚定 w1
        let leadingSilence = SilenceGap(rawStart: 0.0, rawEnd: 1.0, effectiveStart: 0.1, effectiveEnd: 0.9, isCut: true)
        let tieSilence = SilenceGap(rawStart: 1.0, rawEnd: 1.0, effectiveStart: 1.0, effectiveEnd: 1.0, isCut: false)

        let parasWithLeading = TimelineSplicer.buildManuscriptParagraphs(words: [w1, w2], silences: [leadingSilence, tieSilence])
        let parasWithoutLeading = TimelineSplicer.buildManuscriptParagraphs(words: [w1, w2], silences: [])

        #expect(parasWithLeading.count == 1)
        #expect(parasWithLeading[0].id == parasWithoutLeading[0].id)
        #expect(parasWithLeading[0].id == "para-w-\(w1.id.uuidString)")
    }

    @Test("静音检测防重复 UUID 与切换节奏预设强制重置手动保留态")
    func silenceDetectorUniqueUUIDOnSplitAndPresetReset() {
        // 先构造一段宽静音 [0.4s, 2.4s]，再人为在中间插高能量将其劈成两段，验证不会复用同一个 old.id
        var rmsWide = Array(repeating: Float(-12.0), count: 140)
        for idx in 20..<120 { rmsWide[idx] = -50.0 }
        let wfWide = WaveformEnvelope(binDuration: 0.02, peaks: rmsWide.map { _ in Float(0.1) }, rmsDB: rmsWide, totalDuration: 2.8)
        let initial = SilenceDetector.detect(in: wfWide, settings: SilenceSettings(thresholdDB: -35, minDuration: 0.3, paddingMs: 50, autoCutSilences: true))
        #expect(initial.count == 1)

        var rmsSplit = rmsWide
        for idx in 60..<80 { rmsSplit[idx] = -10.0 }
        let wfSplit = WaveformEnvelope(binDuration: 0.02, peaks: rmsSplit.map { _ in Float(0.1) }, rmsDB: rmsSplit, totalDuration: 2.8)
        let splitGaps = SilenceDetector.detect(in: wfSplit, settings: SilenceSettings(thresholdDB: -35, minDuration: 0.3, paddingMs: 50, autoCutSilences: true), previousGaps: initial)
        #expect(splitGaps.count == 2)
        #expect(splitGaps[0].id != splitGaps[1].id)

        // 手动改为保留后，resetCutStates=true 应重置为跟随预设 autoCutSilences=true
        var manuallyKept = splitGaps
        manuallyKept[0].isCut = false
        let afterPreset = SilenceDetector.detect(
            in: wfSplit,
            settings: SilenceSettings(thresholdDB: -32, minDuration: 0.3, paddingMs: 55, autoCutSilences: true),
            previousGaps: manuallyKept,
            resetCutStates: true
        )
        let allCut = afterPreset.allSatisfy { $0.isCut }
        #expect(allCut)
    }

    @Test("SilenceRhythmPreset 匹配与自定义回退")
    func silenceRhythmPresetMatching() {
        for preset in SilenceRhythmPreset.allCases {
            let s = SilenceSettings(thresholdDB: preset.thresholdDB, minDuration: preset.minDuration, paddingMs: preset.paddingMs, autoCutSilences: true)
            #expect(SilenceRhythmPreset.matching(s) == preset)
        }
        let custom = SilenceSettings(thresholdDB: -44, minDuration: 0.9, paddingMs: 180, autoCutSilences: true)
        #expect(SilenceRhythmPreset.matching(custom) == nil)
    }

    @Test("查找替换边界：空串替换标记 manual、严禁跨已删词或大间隙误合并、保留强制断句")
    func transcriptReplacerManualReasonAndAdjacencyGuard() {
        let words = [
            TranscriptWord(text: "好", start: 0.0, end: 0.2),
            TranscriptWord(text: "废话", start: 0.25, end: 0.8, isDeleted: true, deletionReason: .manual),
            TranscriptWord(text: "吧", start: 0.85, end: 1.0),
            TranscriptWord(text: "剪", start: 2.0, end: 2.2),
            TranscriptWord(text: "映", start: 2.22, end: 2.5, manualLineBreakAfter: true)
        ]

        // 「好」与「吧」之间隔着已删除词且不物理相邻，绝不能被跨词合并为「好吧」
        let noCrossMerge = TranscriptReplacer.replaceAll(in: words, find: "好吧", replace: "行")
        #expect(noCrossMerge.hitCount == 0)

        // 真正紧邻的「剪」+「映」合并后必须保留末尾词的 manualLineBreakAfter
        let merged = TranscriptReplacer.replaceAll(in: words, find: "剪映", replace: "剪映专业版")
        #expect(merged.hitCount == 1)
        #expect(merged.updatedWords.last?.text == "剪映专业版")
        #expect(merged.updatedWords.last?.manualLineBreakAfter == true)

        // 替换为空串必须打上 deletionReason == .manual
        let deleted = TranscriptReplacer.replaceAll(in: merged.updatedWords, find: "剪映专业版", replace: "")
        #expect(deleted.hitCount == 1)
        #expect(deleted.updatedWords.last?.isDeleted == true)
        #expect(deleted.updatedWords.last?.deletionReason == .manual)
    }

    @Test("NG 与口癖误杀防线：正常「不对」「信用卡了」「名额」「第6点」均不受伤")
    func fillerAndRetakeFalsePositiveGuards() {
        let words = [
            TranscriptWord(text: "这样做其实不对的，", start: 0.0, end: 1.2),
            TranscriptWord(text: "我刚办了信用卡了，", start: 1.4, end: 2.6),
            TranscriptWord(text: "名额", start: 2.8, end: 3.1),
            TranscriptWord(text: "只剩三个了。", start: 3.1, end: 4.0),
            TranscriptWord(text: "第6点是剪辑很快，", start: 4.3, end: 5.5),
            TranscriptWord(text: "第7点是字幕很准。", start: 5.7, end: 6.9),
            // 仅 2 字相同前缀不应误判为短前缀重启
            TranscriptWord(text: "今天很好。", start: 7.2, end: 8.0),
            TranscriptWord(text: "今天我们讲一下剪辑。", start: 8.2, end: 9.8)
        ]

        let result = FillerAndRetakeDetector.detectAndApply(in: words, settings: AutoCleanSettings(autoCutRetakes: true, autoCutFillers: true))
        #expect(result.allSatisfy { !$0.isDeleted })
    }

    @Test("字幕时间钳位与严格不重叠，超长词切分保留强制断句标记")
    func subtitleFormatterClampsAndPreventsOverlap() {
        let words = [
            TranscriptWord(text: "这是一个非常非常长超过行宽限制的连续超级词组", start: 0.0, end: 2.0, manualLineBreakAfter: true),
            TranscriptWord(text: "紧跟其后的第二句", start: 2.0, end: 3.2)
        ]
        let keeps = [TimeIntervalRange(start: 0.0, end: 3.0)] // 故意截短至 3.0s
        let cues = SubtitleFormatter.buildCues(
            words: words,
            keepRanges: keeps,
            settings: SubtitleSettings(punctuationPolicy: .keepAll, maxCharsPerLine: 10)
        )
        #expect(cues.count >= 3)
        for i in 0..<cues.count {
            #expect(cues[i].end <= 3.0001)
            if i + 1 < cues.count {
                #expect(cues[i].end <= cues[i + 1].start + 0.0001)
            }
        }
    }

    @Test("Codable 畸形数据反序列化不变量钳位")
    func codableMalformedJSONClampsInvariants() throws {
        let badRange = try JSONDecoder().decode(TimeIntervalRange.self, from: Data(#"{"start":8.0,"end":3.0}"#.utf8))
        #expect(badRange.start == 8.0 && badRange.end == 8.0)

        let badSilence = try JSONDecoder().decode(
            SilenceSettings.self,
            from: Data(#"{"thresholdDB":20,"minDuration":-5,"paddingMs":9999,"autoCutSilences":true}"#.utf8)
        )
        #expect(badSilence.thresholdDB <= -10.0)
        #expect(badSilence.minDuration >= 0.1)
        #expect(badSilence.paddingMs <= 400.0)

        let badSubtitle = try JSONDecoder().decode(
            SubtitleSettings.self,
            from: Data(#"{"punctuationPolicy":"stripAll","maxCharsPerLine":999}"#.utf8)
        )
        #expect(badSubtitle.maxCharsPerLine == 40)
    }

    @Test("工程持久化：损坏索引备份重建、旧快照清理与 schemaVersion 严格校验")
    func projectPersistenceCorruptRebuildStaleCleanupAndSchemaCheck() throws {
        let fm = FileManager.default
        let cachesBase = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let testBox = cachesBase.appendingPathComponent("PaperCutPersistEdge_\(UUID().uuidString.prefix(8))", isDirectory: true)
        let projectsRoot = testBox.appendingPathComponent("Projects", isDirectory: true)
        try fm.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: testBox) }

        let media = testBox.appendingPathComponent("demo_edge.mp4")
        try Data("v1".utf8).write(to: media)
        let id1 = try #require(ProjectPersistenceService.mediaIdentity(for: media))
        let meta = MediaMetadata(url: media, duration: 10, naturalSize: CGSize(width: 1920, height: 1080), frameRate: 30, hasVideoTrack: true, hasAudioTrack: true)
        let wf = WaveformEnvelope(binDuration: 0.02, peaks: [0.5], rmsDB: [-20], totalDuration: 10)
        let snap1 = ProjectSnapshot(
            id: id1.id,
            mediaPath: media.standardizedFileURL.path,
            mediaFileSize: id1.size,
            mediaModifiedTimestamp: id1.modifiedTimestamp,
            metadata: meta,
            waveform: wf,
            words: [TranscriptWord(text: "测试", start: 0.1, end: 0.8)],
            silences: [],
            silenceSettings: SilenceSettings(),
            subtitleSettings: SubtitleSettings(),
            autoCleanSettings: AutoCleanSettings(),
            engineKind: .senseVoice,
            lastPlayheadTime: 1.0
        )
        let list1 = try ProjectPersistenceService.saveSnapshot(snap1, roughCutDuration: 9.0, savedPercentage: 10, rootDirectory: projectsRoot)
        #expect(list1.count == 1)

        // 破坏 recent_projects.json -> listRecentProjects 应自动备份并从 *.papercut.json 重建
        let indexURL = projectsRoot.appendingPathComponent("recent_projects.json")
        try Data("{corrupt".utf8).write(to: indexURL)
        let rebuilt = ProjectPersistenceService.listRecentProjects(rootDirectory: projectsRoot)
        #expect(rebuilt.count == 1)
        #expect(rebuilt[0].id == id1.id)
        #expect(fm.fileExists(atPath: projectsRoot.appendingPathComponent("recent_projects.corrupt.json").path))

        // 同路径视频变化后保存新快照 -> 旧 ID 的 .papercut.json 必须被自动删除
        try Data("v2-longer-content".utf8).write(to: media)
        let id2 = try #require(ProjectPersistenceService.mediaIdentity(for: media))
        #expect(id2.id != id1.id)
        let snap2 = ProjectSnapshot(
            id: id2.id,
            mediaPath: media.standardizedFileURL.path,
            mediaFileSize: id2.size,
            mediaModifiedTimestamp: id2.modifiedTimestamp,
            metadata: meta,
            waveform: wf,
            words: [TranscriptWord(text: "新版", start: 0.1, end: 0.8)],
            silences: [],
            silenceSettings: SilenceSettings(),
            subtitleSettings: SubtitleSettings(),
            autoCleanSettings: AutoCleanSettings(),
            engineKind: .senseVoice,
            lastPlayheadTime: 2.0
        )
        _ = try ProjectPersistenceService.saveSnapshot(snap2, roughCutDuration: 8.0, savedPercentage: 20, rootDirectory: projectsRoot)
        #expect(!fm.fileExists(atPath: projectsRoot.appendingPathComponent("\(id1.id).papercut.json").path))
        #expect(fm.fileExists(atPath: projectsRoot.appendingPathComponent("\(id2.id).papercut.json").path))

        // schemaVersion 不匹配时 loadSnapshot(byID:) 必须返回 nil
        let futureSnap = ProjectSnapshot(
            schemaVersion: 99,
            id: "future_schema_id",
            mediaPath: media.standardizedFileURL.path,
            mediaFileSize: id2.size,
            mediaModifiedTimestamp: id2.modifiedTimestamp,
            metadata: meta,
            waveform: wf,
            words: [],
            silences: [],
            silenceSettings: SilenceSettings(),
            subtitleSettings: SubtitleSettings(),
            autoCleanSettings: AutoCleanSettings(),
            engineKind: .senseVoice,
            lastPlayheadTime: 0
        )
        let futureData = try JSONEncoder().encode(futureSnap)
        try futureData.write(to: projectsRoot.appendingPathComponent("future_schema_id.papercut.json"))
        #expect(ProjectPersistenceService.loadSnapshot(byID: "future_schema_id", rootDirectory: projectsRoot) == nil)
    }

    @Test("导出器边界：0 段保留拒绝导出 + 纯音频 M4A 无视频轨端到端导出")
    func roughCutExporterEmptyKeepRejectionAndAudioOnlyM4AExport() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("PaperCutAudioOnlyExp_\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: dir)
            AudioWaveformExtractor.cleanupTemporaryFiles()
        }

        // 生成纯音频 16kHz PCM WAV 文件用于测试纯音频导入与 M4A 导出
        let wavURL = dir.appendingPathComponent("voice_only.wav")
        try makeSilentVoiceWAV(at: wavURL, durationSec: 2.0)

        let payload = try await AudioWaveformExtractor.extract(from: wavURL)
        #expect(payload.metadata.hasVideoTrack == false)
        #expect(payload.metadata.hasAudioTrack == true)

        // 1. 0 段保留必须拒绝并抛出 nothingLeftToExport
        do {
            _ = try await RoughCutExporter.export(
                sourceURL: wavURL,
                metadata: payload.metadata,
                keepRanges: [],
                cues: [],
                customOutputDirectory: dir,
                onProgress: { _ in }
            )
            Issue.record("Expected nothingLeftToExport error")
        } catch PaperCutDomainError.nothingLeftToExport {
            // expected
        }

        // 2. 正常纯音频片段导出为 .m4a + .srt
        let keeps = [TimeIntervalRange(start: 0.2, end: 1.5)]
        let cues = [SubtitleCue(id: 1, start: 0.0, end: 1.2, sourceStart: 0.2, sourceEnd: 1.4, text: "纯音频播客测试")]
        let artifacts = try await RoughCutExporter.export(
            sourceURL: wavURL,
            metadata: payload.metadata,
            keepRanges: keeps,
            cues: cues,
            customOutputDirectory: dir,
            onProgress: { _ in }
        )
        #expect(artifacts.videoURL.pathExtension.lowercased() == "m4a")
        #expect(fm.fileExists(atPath: artifacts.videoURL.path))
        #expect(fm.fileExists(atPath: artifacts.srtURL.path))
    }

    private func makeSilentVoiceWAV(at url: URL, durationSec: Double) throws {
        let sampleRate: Double = 16_000
        let frameCount = AVAudioFrameCount(sampleRate * durationSec)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw PaperCutDomainError.exportFailed(reason: "WAV buffer init failed")
        }
        buffer.frameLength = frameCount
        if let ch = buffer.int16ChannelData?[0] {
            for i in 0..<Int(frameCount) {
                let t = Double(i) / sampleRate
                ch[i] = Int16(sin(2.0 * .pi * 440.0 * t) * 4000.0)
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        try file.write(from: buffer)
    }
}
