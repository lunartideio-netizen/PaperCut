import CoreGraphics
import Foundation

/// 剪映专业版（JianyingPro / VideoFusion-macOS）本地明文草稿无损生成器
/// - 零重编码：直接按保留区间（Keep Ranges）在主轨道切片引用原视频/音频文件
/// - 原生字幕：生成独立可编辑文本字幕轨（居中白字黑描边、底部安全区，进剪映可一键全选换花字）
/// - 防丢素材：仅当原素材位于系统临时目录（如内置 14 秒测试样片）时自动拷入草稿 Resources 子目录
public enum JianyingDraftExporter {
    private static let microsecondsPerSecond: Double = 1_000_000.0

    // MARK: - 1. 自动探测本机剪映草稿库根目录

    /// 按优先级探测本机剪映草稿库目录（`com.lveditor.draft`）：
    /// 1. 用户在 PaperCut 内手动指定的目录（若存在）
    /// 2. 剪映配置文件 `globalSetting` 中的 `currentCustomDraftPath=`
    /// 3. macOS 剪映标准默认草稿路径（非沙盒与容器路径）
    public static func detectDraftRootDirectory(
        customOverride: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        if let customOverride,
           fm.fileExists(atPath: customOverride.path, isDirectory: &isDir),
           isDir.boolValue {
            return customOverride
        }

        let configCandidates = [
            homeDirectory.appendingPathComponent("Movies/JianyingPro/User Data/Config/globalSetting"),
            homeDirectory.appendingPathComponent(
                "Library/Containers/com.lemon.lvpro/Data/Movies/JianyingPro/User Data/Config/globalSetting"
            )
        ]

        for cfgURL in configCandidates {
            if let configured = parseCurrentCustomDraftPath(fromGlobalSettingAt: cfgURL),
               fm.fileExists(atPath: configured.path, isDirectory: &isDir),
               isDir.boolValue {
                return configured
            }
        }

        let defaultDraftRoots = [
            homeDirectory.appendingPathComponent("Movies/JianyingPro/User Data/Projects/com.lveditor.draft"),
            homeDirectory.appendingPathComponent(
                "Library/Containers/com.lemon.lvpro/Data/Movies/JianyingPro/User Data/Projects/com.lveditor.draft"
            )
        ]

        for candidate in defaultDraftRoots {
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }

        return nil
    }

    /// 解析剪映 `globalSetting` INI 中的 `currentCustomDraftPath=...`
    public static func parseCurrentCustomDraftPath(fromGlobalSettingAt configURL: URL) -> URL? {
        guard let content = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("currentCustomDraftPath=") else { continue }
            let value = String(line.dropFirst("currentCustomDraftPath=".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            return URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
        }
        return nil
    }

    // MARK: - 2. 防重名草稿名计算

    /// 计算不覆盖旧草稿的新名称：`<片名>_纸剪`、`<片名>_纸剪_2`、`<片名>_纸剪_3`…
    public static func makeUniqueDraftName(for sourceURL: URL, in draftRootURL: URL) -> String {
        let rawBase = sourceURL.deletingPathExtension().lastPathComponent
        let sanitizedBase = sanitizeDraftFolderName(rawBase)
        let stem = "\(sanitizedBase)_纸剪"
        let fm = FileManager.default

        if !fm.fileExists(atPath: draftRootURL.appendingPathComponent(stem).path) {
            return stem
        }

        var index = 2
        while fm.fileExists(atPath: draftRootURL.appendingPathComponent("\(stem)_\(index)").path) {
            index += 1
        }
        return "\(stem)_\(index)"
    }

    private static func sanitizeDraftFolderName(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw.components(separatedBy: illegal).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "口播粗剪" : cleaned
    }

    // MARK: - 3. 写入完整剪映草稿并同步 root_meta_info.json

    public static func exportDraft(
        sourceURL: URL,
        metadata: MediaMetadata,
        keepRanges: [TimeIntervalRange],
        cues: [SubtitleCue],
        draftRootURL: URL,
        audioCrossfadeMs: Double = 15.0,
        registerInRootMeta: Bool = true
    ) throws -> JianyingDraftArtifacts {
        let validRanges = keepRanges
            .map { $0.clamped(to: metadata.duration) }
            .filter { $0.duration >= 0.02 }
        let keptDuration = TimelineSplicer.totalKeptDuration(validRanges)
        guard !validRanges.isEmpty, keptDuration >= 0.04 else {
            throw PaperCutDomainError.nothingLeftToExport
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: draftRootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw PaperCutDomainError.jianyingDraftRootNotFound
        }

        let draftName = makeUniqueDraftName(for: sourceURL, in: draftRootURL)
        let draftFolderURL = draftRootURL.appendingPathComponent(draftName, isDirectory: true)
        let draftID = UUID().uuidString.uppercased()
        let nowMicroseconds = Int64(Date().timeIntervalSince1970 * microsecondsPerSecond)
        let nowSeconds = Int64(Date().timeIntervalSince1970)

        try fm.createDirectory(at: draftFolderURL, withIntermediateDirectories: true)

        do {
            // 若原素材处于系统临时目录（例如内置 14 秒测试片，退出 PaperCut 会被清理），拷入草稿 Resources 目录防丢失
            let (effectiveMediaURL, copiedTempMedia) = try resolvePersistentMediaURL(
                sourceURL: sourceURL,
                draftFolderURL: draftFolderURL
            )

            let totalSourceUs = max(40_000, toMicroseconds(metadata.duration))
            let canvasWidth: Int
            let canvasHeight: Int
            if metadata.hasVideoTrack, metadata.naturalSize.width >= 2, metadata.naturalSize.height >= 2 {
                canvasWidth = Int(metadata.naturalSize.width.rounded())
                canvasHeight = Int(metadata.naturalSize.height.rounded())
            } else {
                canvasWidth = 1920
                canvasHeight = 1080
            }
            let fpsValue = (metadata.frameRate.isFinite && metadata.frameRate > 1.0 && metadata.frameRate <= 240.0)
                ? (metadata.frameRate * 100).rounded() / 100.0
                : 30.0

            // 构建主媒体素材与切片片段（严格无间隙紧贴、严格不越界，并挂载 15ms 微型音频淡化防硬切爆音）
            let mediaMaterialID = hexUUID()
            let fadeUs = Int64((max(0, min(50, audioCrossfadeMs)) * 1_000.0).rounded())
            var speedMaterials: [[String: Any]] = []
            var audioFadeMaterials: [[String: Any]] = []
            var mainSegments: [[String: Any]] = []
            var timelineCursorUs: Int64 = 0

            let normalizedRanges: [(startUs: Int64, durationUs: Int64)] = validRanges.compactMap { range in
                let srcStartUs = min(totalSourceUs - 20_000, max(0, toMicroseconds(range.start)))
                let srcEndUs = min(totalSourceUs, max(srcStartUs + 20_000, toMicroseconds(range.end)))
                let segDurationUs = srcEndUs - srcStartUs
                return segDurationUs >= 20_000 ? (srcStartUs, segDurationUs) : nil
            }

            for (segIdx, item) in normalizedRanges.enumerated() {
                let srcStartUs = item.startUs
                let segDurationUs = item.durationUs

                let speedID = hexUUID()
                speedMaterials.append([
                    "curve_speed": NSNull(),
                    "id": speedID,
                    "mode": 0,
                    "speed": 1.0,
                    "type": "speed"
                ])

                var extraRefs: [String] = [speedID]
                if fadeUs >= 5_000, segDurationUs >= max(120_000, fadeUs * 4) {
                    let fadeInUs: Int64 = segIdx > 0 ? fadeUs : 0
                    let fadeOutUs: Int64 = (segIdx + 1 < normalizedRanges.count) ? fadeUs : 0
                    if fadeInUs > 0 || fadeOutUs > 0 {
                        let fadeID = hexUUID()
                        audioFadeMaterials.append([
                            "fade_in_duration": fadeInUs,
                            "fade_out_duration": fadeOutUs,
                            "fade_type": 0,
                            "id": fadeID,
                            "type": "audio_fade"
                        ])
                        extraRefs.append(fadeID)
                    }
                }

                var segment: [String: Any] = [
                    "common_keyframes": [Any](),
                    "extra_material_refs": extraRefs,
                    "id": hexUUID(),
                    "is_tone_modify": false,
                    "keyframe_refs": [Any](),
                    "last_nonzero_volume": 1.0,
                    "material_id": mediaMaterialID,
                    "render_index": 0,
                    "reverse": false,
                    "source_timerange": [
                        "duration": segDurationUs,
                        "start": srcStartUs
                    ],
                    "speed": 1.0,
                    "target_timerange": [
                        "duration": segDurationUs,
                        "start": timelineCursorUs
                    ],
                    "track_attribute": 0,
                    "track_render_index": 0,
                    "visible": true,
                    "volume": 1.0
                ]

                if metadata.hasVideoTrack {
                    segment["enable_adjust"] = true
                    segment["enable_color_correct_adjust"] = false
                    segment["enable_color_curves"] = true
                    segment["enable_color_match_adjust"] = false
                    segment["enable_color_wheels"] = true
                    segment["enable_lut"] = true
                    segment["enable_smart_color_adjust"] = false
                    segment["clip"] = makeClipSettings(transformX: 0.0, transformY: 0.0)
                    segment["hdr_settings"] = ["intensity": 1.0, "mode": 1, "nits": 1000]
                    segment["uniform_scale"] = ["on": true, "value": 1.0]
                } else {
                    segment["clip"] = NSNull()
                    segment["hdr_settings"] = NSNull()
                }

                mainSegments.append(segment)
                timelineCursorUs += segDurationUs
            }

            guard !mainSegments.isEmpty, timelineCursorUs > 0 else {
                throw PaperCutDomainError.nothingLeftToExport
            }

            // 构建独立原生可编辑字幕轨（严格消除微秒级四舍五入重叠，保证全部落在同一条字幕轨便于全选改花字）
            let normalizedSubs = normalizeNonOverlappingSubtitles(
                cues: cues,
                maxTimelineUs: timelineCursorUs
            )
            var textMaterials: [[String: Any]] = []
            var textSegments: [[String: Any]] = []
            let fontSize: Double = metadata.isVertical ? 8.0 : 7.0

            for sub in normalizedSubs {
                let textMatID = hexUUID()
                let textSpeedID = hexUUID()
                speedMaterials.append([
                    "curve_speed": NSNull(),
                    "id": textSpeedID,
                    "mode": 0,
                    "speed": 1.0,
                    "type": "speed"
                ])

                let contentJSON = try serializeSubtitleContentJSON(
                    text: sub.text,
                    fontSize: fontSize
                )

                textMaterials.append([
                    "alignment": 1, // 居中对齐
                    "check_flag": 15, // 7 (基础混合) | 8 (黑色描边)
                    "content": contentJSON,
                    "force_apply_line_max_width": false,
                    "global_alpha": 1.0,
                    "id": textMatID,
                    "letter_spacing": 0.0,
                    "line_feed": 1,
                    "line_max_width": 0.86,
                    "line_spacing": 0.02,
                    "type": "subtitle",
                    "typesetting": 0
                ])

                textSegments.append([
                    "clip": makeClipSettings(transformX: 0.0, transformY: -0.78),
                    "common_keyframes": [Any](),
                    "enable_adjust": false,
                    "enable_color_correct_adjust": false,
                    "enable_color_curves": true,
                    "enable_color_match_adjust": false,
                    "enable_color_wheels": true,
                    "enable_lut": true,
                    "enable_smart_color_adjust": false,
                    "extra_material_refs": [textSpeedID],
                    "id": hexUUID(),
                    "is_tone_modify": false,
                    "keyframe_refs": [Any](),
                    "last_nonzero_volume": 1.0,
                    "material_id": textMatID,
                    "render_index": 1,
                    "reverse": false,
                    "source_timerange": NSNull(),
                    "speed": 1.0,
                    "target_timerange": [
                        "duration": sub.durationUs,
                        "start": sub.startUs
                    ],
                    "track_attribute": 0,
                    "track_render_index": 0,
                    "uniform_scale": ["on": true, "value": 1.0],
                    "visible": true,
                    "volume": 1.0
                ])
            }

            // 组装 materials 字典（补齐剪映完整字段表）
            var videoMaterials: [[String: Any]] = []
            var audioMaterials: [[String: Any]] = []
            if metadata.hasVideoTrack {
                videoMaterials.append([
                    "audio_fade": NSNull(),
                    "category_id": "",
                    "category_name": "local",
                    "check_flag": 63487,
                    "crop": [
                        "lower_left_x": 0.0,
                        "lower_left_y": 1.0,
                        "lower_right_x": 1.0,
                        "lower_right_y": 1.0,
                        "upper_left_x": 0.0,
                        "upper_left_y": 0.0,
                        "upper_right_x": 1.0,
                        "upper_right_y": 0.0
                    ],
                    "crop_ratio": "free",
                    "crop_scale": 1.0,
                    "duration": totalSourceUs,
                    "height": canvasHeight,
                    "id": mediaMaterialID,
                    "local_material_id": "",
                    "material_id": mediaMaterialID,
                    "material_name": effectiveMediaURL.lastPathComponent,
                    "media_path": "",
                    "path": effectiveMediaURL.path,
                    "type": "video",
                    "width": canvasWidth
                ])
            } else {
                audioMaterials.append([
                    "app_id": 0,
                    "category_id": "",
                    "category_name": "local",
                    "check_flag": 3,
                    "copyright_limit_type": "none",
                    "duration": totalSourceUs,
                    "effect_id": "",
                    "formula_id": "",
                    "id": mediaMaterialID,
                    "local_material_id": mediaMaterialID,
                    "music_id": mediaMaterialID,
                    "name": effectiveMediaURL.lastPathComponent,
                    "path": effectiveMediaURL.path,
                    "source_platform": 0,
                    "type": "music",
                    "wave_points": [Any]()
                ])
            }

            var tracks: [[String: Any]] = [
                [
                    "attribute": 0,
                    "flag": 0,
                    "id": hexUUID(),
                    "is_default_name": true,
                    "name": "",
                    "segments": mainSegments,
                    "type": metadata.hasVideoTrack ? "video" : "audio"
                ]
            ]

            if !textSegments.isEmpty {
                tracks.append([
                    "attribute": 0,
                    "flag": 0,
                    "id": hexUUID(),
                    "is_default_name": true,
                    "name": "",
                    "segments": textSegments,
                    "type": "text"
                ])
            }

            let draftContentDict = buildDraftContentDictionary(
                draftID: draftID,
                draftName: draftName,
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight,
                fps: fpsValue,
                durationUs: timelineCursorUs,
                nowSeconds: nowSeconds,
                videos: videoMaterials,
                audios: audioMaterials,
                audioFades: audioFadeMaterials,
                speeds: speedMaterials,
                texts: textMaterials,
                tracks: tracks
            )

            let draftMetaDict = buildDraftMetaDictionary(
                draftID: draftID,
                draftName: draftName,
                draftFolderURL: draftFolderURL,
                draftRootURL: draftRootURL,
                durationUs: timelineCursorUs,
                nowMicroseconds: nowMicroseconds,
                mediaURL: effectiveMediaURL,
                sourceDurationUs: totalSourceUs,
                width: canvasWidth,
                height: canvasHeight,
                hasVideoTrack: metadata.hasVideoTrack
            )

            let contentData = try encodePrettyJSON(draftContentDict)
            let metaData = try encodePrettyJSON(draftMetaDict)

            // 同时写入 draft_info.json（剪映 6.x~11.x macOS 主索引文件）与 draft_content.json（跨版本兼容）
            let draftInfoURL = draftFolderURL.appendingPathComponent("draft_info.json")
            let draftContentURL = draftFolderURL.appendingPathComponent("draft_content.json")
            let draftMetaURL = draftFolderURL.appendingPathComponent("draft_meta_info.json")

            try contentData.write(to: draftInfoURL, options: .atomic)
            try contentData.write(to: draftContentURL, options: .atomic)
            try metaData.write(to: draftMetaURL, options: .atomic)

            // 仅当剪映未运行（或允许注册主索引）时才更新 root_meta_info.json，防止与剪映内存缓存冲突
            if registerInRootMeta {
                try registerDraftInRootMetaInfo(
                    draftRootURL: draftRootURL,
                    draftFolderURL: draftFolderURL,
                    draftInfoURL: draftInfoURL,
                    draftID: draftID,
                    draftName: draftName,
                    durationUs: timelineCursorUs,
                    nowMicroseconds: nowMicroseconds
                )
            }

            return JianyingDraftArtifacts(
                draftID: draftID,
                draftName: draftName,
                draftFolderURL: draftFolderURL,
                draftRootURL: draftRootURL,
                clipCount: mainSegments.count,
                subtitleCount: textSegments.count,
                originalDuration: metadata.duration,
                exportedDuration: Double(timelineCursorUs) / microsecondsPerSecond,
                copiedTemporaryMedia: copiedTempMedia
            )
        } catch {
            try? fm.removeItem(at: draftFolderURL)
            if let domainErr = error as? PaperCutDomainError {
                throw domainErr
            }
            throw PaperCutDomainError.jianyingImportFailed(reason: error.localizedDescription)
        }
    }

    // MARK: - 4. 临时目录素材持久化保护

    public static func isTemporaryMediaFile(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL.path
        let sysTemp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        return standardized.hasPrefix(sysTemp)
            || standardized.hasPrefix("/tmp/")
            || standardized.hasPrefix("/private/tmp/")
            || standardized.hasPrefix("/private/var/folders/")
            || standardized.hasPrefix("/var/folders/")
    }

    private static func resolvePersistentMediaURL(
        sourceURL: URL,
        draftFolderURL: URL
    ) throws -> (url: URL, copied: Bool) {
        guard isTemporaryMediaFile(sourceURL) else {
            return (sourceURL, false)
        }
        let resourcesDir = draftFolderURL.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        let destURL = resourcesDir.appendingPathComponent(sourceURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destURL)
        return (destURL, true)
    }

    // MARK: - 5. 字幕防重叠与 JSON 组装辅助

    private struct NormalizedSubtitleSlice {
        let startUs: Int64
        let durationUs: Int64
        let text: String
    }

    private static func normalizeNonOverlappingSubtitles(
        cues: [SubtitleCue],
        maxTimelineUs: Int64
    ) -> [NormalizedSubtitleSlice] {
        let sorted = cues
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { return [] }

        var rawPairs: [(start: Int64, end: Int64, text: String)] = []
        rawPairs.reserveCapacity(sorted.count)
        for cue in sorted {
            let s = max(0, toMicroseconds(cue.start))
            let e = max(s + 60_000, toMicroseconds(cue.end))
            rawPairs.append((s, e, cue.text))
        }

        var result: [NormalizedSubtitleSlice] = []
        result.reserveCapacity(rawPairs.count)
        var cursorUs: Int64 = 0

        for idx in rawPairs.indices {
            let item = rawPairs[idx]
            let startUs = max(cursorUs, item.start)
            guard startUs < maxTimelineUs else { break }

            var endUs = min(maxTimelineUs, max(startUs + 40_000, item.end))
            if idx + 1 < rawPairs.count {
                let nextRawStart = rawPairs[idx + 1].start
                if nextRawStart > startUs && endUs > nextRawStart {
                    endUs = nextRawStart
                }
            }
            let durationUs = endUs - startUs
            guard durationUs >= 20_000 else { continue }

            result.append(NormalizedSubtitleSlice(startUs: startUs, durationUs: durationUs, text: item.text))
            cursorUs = endUs
        }

        return result
    }

    private static func serializeSubtitleContentJSON(text: String, fontSize: Double) throws -> String {
        let charCount = text.unicodeScalars.count
        let payload: [String: Any] = [
            "styles": [
                [
                    "bold": false,
                    "fill": [
                        "alpha": 1.0,
                        "content": [
                            "render_type": "solid",
                            "solid": [
                                "alpha": 1.0,
                                "color": [1.0, 1.0, 1.0]
                            ]
                        ]
                    ],
                    "italic": false,
                    "range": [0, charCount],
                    "size": fontSize,
                    "strokes": [
                        [
                            "content": [
                                "solid": [
                                    "alpha": 1.0,
                                    "color": [0.0, 0.0, 0.0]
                                ]
                            ],
                            "width": 0.08
                        ]
                    ],
                    "underline": false
                ]
            ],
            "text": text
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{\"text\":\"\"}"
    }

    private static func makeClipSettings(transformX: Double, transformY: Double) -> [String: Any] {
        [
            "alpha": 1.0,
            "flip": ["horizontal": false, "vertical": false],
            "rotation": 0.0,
            "scale": ["x": 1.0, "y": 1.0],
            "transform": ["x": transformX, "y": transformY]
        ]
    }

    private static func buildDraftContentDictionary(
        draftID: String,
        draftName: String,
        canvasWidth: Int,
        canvasHeight: Int,
        fps: Double,
        durationUs: Int64,
        nowSeconds: Int64,
        videos: [[String: Any]],
        audios: [[String: Any]],
        audioFades: [[String: Any]],
        speeds: [[String: Any]],
        texts: [[String: Any]],
        tracks: [[String: Any]]
    ) -> [String: Any] {
        let platformInfo: [String: Any] = [
            "app_id": 3704,
            "app_source": "lv",
            "app_version": "5.9.0",
            "os": "mac"
        ]

        let materials: [String: Any] = [
            "ai_translates": [Any](),
            "audio_balances": [Any](),
            "audio_effects": [Any](),
            "audio_fades": audioFades,
            "audio_track_indexes": [Any](),
            "audios": audios,
            "beats": [Any](),
            "canvases": [Any](),
            "chromas": [Any](),
            "color_curves": [Any](),
            "digital_humans": [Any](),
            "drafts": [Any](),
            "effects": [Any](),
            "flowers": [Any](),
            "green_screens": [Any](),
            "handwrites": [Any](),
            "hsl": [Any](),
            "images": [Any](),
            "log_color_wheels": [Any](),
            "loudnesses": [Any](),
            "manual_deformations": [Any](),
            "masks": [Any](),
            "material_animations": [Any](),
            "material_colors": [Any](),
            "multi_language_refs": [Any](),
            "placeholders": [Any](),
            "plugin_effects": [Any](),
            "primary_color_wheels": [Any](),
            "realtime_denoises": [Any](),
            "shapes": [Any](),
            "smart_crops": [Any](),
            "smart_relights": [Any](),
            "sound_channel_mappings": [Any](),
            "speeds": speeds,
            "stickers": [Any](),
            "tail_leaders": [Any](),
            "text_templates": [Any](),
            "texts": texts,
            "time_marks": [Any](),
            "transitions": [Any](),
            "video_effects": [Any](),
            "video_trackings": [Any](),
            "videos": videos,
            "vocal_beautifys": [Any](),
            "vocal_separations": [Any]()
        ]

        return [
            "canvas_config": [
                "height": canvasHeight,
                "ratio": "original",
                "width": canvasWidth
            ],
            "color_space": 0,
            "config": [
                "adjust_max_index": 1,
                "attachment_info": [Any](),
                "combination_max_index": 1,
                "export_range": NSNull(),
                "extract_audio_last_index": 1,
                "lyrics_recognition_id": "",
                "lyrics_sync": true,
                "lyrics_taskinfo": [Any](),
                "maintrack_adsorb": true,
                "material_save_mode": 0,
                "multi_language_current": "none",
                "multi_language_list": [Any](),
                "multi_language_main": "none",
                "multi_language_mode": "none",
                "original_sound_last_index": 1,
                "record_audio_last_index": 1,
                "sticker_max_index": 1,
                "subtitle_keywords_config": NSNull(),
                "subtitle_recognition_id": "",
                "subtitle_sync": true,
                "subtitle_taskinfo": [Any](),
                "system_font_list": [Any](),
                "video_mute": false,
                "zoom_info_params": NSNull()
            ],
            "cover": NSNull(),
            "create_time": nowSeconds,
            "duration": durationUs,
            "extra_info": NSNull(),
            "fps": fps,
            "free_render_index_mode_on": false,
            "group_container": NSNull(),
            "id": draftID,
            "keyframe_graph_list": [Any](),
            "keyframes": [
                "adjusts": [Any](),
                "audios": [Any](),
                "effects": [Any](),
                "filters": [Any](),
                "handwrites": [Any](),
                "stickers": [Any](),
                "texts": [Any](),
                "videos": [Any]()
            ],
            "last_modified_platform": platformInfo,
            "materials": materials,
            "mutable_config": NSNull(),
            "name": draftName,
            "new_version": "110.0.0",
            "platform": platformInfo,
            "relationships": [Any](),
            "render_index_track_mode_on": false,
            "retouch_cover": NSNull(),
            "source": "default",
            "static_cover_image_path": "",
            "time_marks": NSNull(),
            "tracks": tracks,
            "update_time": nowSeconds,
            "version": 360000
        ]
    }

    private static func buildDraftMetaDictionary(
        draftID: String,
        draftName: String,
        draftFolderURL: URL,
        draftRootURL: URL,
        durationUs: Int64,
        nowMicroseconds: Int64,
        mediaURL: URL,
        sourceDurationUs: Int64,
        width: Int,
        height: Int,
        hasVideoTrack: Bool
    ) -> [String: Any] {
        let importedMaterialEntry: [String: Any] = [
            "create_time": Int64(Date().timeIntervalSince1970),
            "duration": sourceDurationUs,
            "extra_info": mediaURL.lastPathComponent,
            "file_Path": mediaURL.path,
            "height": hasVideoTrack ? height : 0,
            "id": UUID().uuidString.uppercased(),
            "import_time": Int64(Date().timeIntervalSince1970),
            "import_time_ms": nowMicroseconds,
            "item_source": 1,
            "md5": "",
            "metetype": hasVideoTrack ? "video" : "music",
            "roughcut_time_range": ["duration": -1, "start": -1],
            "sub_time_range": ["duration": -1, "start": -1],
            "type": 0,
            "width": hasVideoTrack ? width : 0
        ]

        return [
            "cloud_package_completed_time": "",
            "draft_cloud_capcut_purchase_info": "",
            "draft_cloud_last_action_download": false,
            "draft_cloud_materials": [Any](),
            "draft_cloud_purchase_info": "",
            "draft_cloud_template_id": "",
            "draft_cloud_tutorial_info": "",
            "draft_cloud_videocut_purchase_info": "",
            "draft_cover": "",
            "draft_deeplink_url": "",
            "draft_enterprise_info": [
                "draft_enterprise_extra": "",
                "draft_enterprise_id": "",
                "draft_enterprise_name": "",
                "enterprise_material": [Any]()
            ],
            "draft_fold_path": draftFolderURL.path,
            "draft_id": draftID,
            "draft_is_ai_packaging_used": false,
            "draft_is_ai_shorts": false,
            "draft_is_ai_translate": false,
            "draft_is_article_video_draft": false,
            "draft_is_from_deeplink": "false",
            "draft_is_invisible": false,
            "draft_materials": [
                ["type": 0, "value": [importedMaterialEntry]],
                ["type": 1, "value": [Any]()],
                ["type": 2, "value": [Any]()],
                ["type": 3, "value": [Any]()],
                ["type": 6, "value": [Any]()],
                ["type": 7, "value": [Any]()],
                ["type": 8, "value": [Any]()]
            ],
            "draft_materials_copied_info": [Any](),
            "draft_name": draftName,
            "draft_new_version": "",
            "draft_removable_storage_device": "",
            "draft_root_path": draftRootURL.path,
            "draft_segment_extra_info": [Any](),
            "draft_timeline_materials_size_": 0,
            "draft_type": "",
            "tm_draft_cloud_completed": "",
            "tm_draft_cloud_modified": 0,
            "tm_draft_create": nowMicroseconds,
            "tm_draft_modified": nowMicroseconds,
            "tm_draft_removed": 0,
            "tm_duration": durationUs
        ]
    }

    private static func registerDraftInRootMetaInfo(
        draftRootURL: URL,
        draftFolderURL: URL,
        draftInfoURL: URL,
        draftID: String,
        draftName: String,
        durationUs: Int64,
        nowMicroseconds: Int64
    ) throws {
        let fm = FileManager.default
        let rootMetaURL = draftRootURL.appendingPathComponent("root_meta_info.json")
        var rootDict: [String: Any] = [
            "all_draft_store": [Any](),
            "draft_ids": 1,
            "root_path": draftRootURL.path
        ]

        if fm.fileExists(atPath: rootMetaURL.path) {
            let existingData: Data
            do {
                existingData = try Data(contentsOf: rootMetaURL)
            } catch {
                throw PaperCutDomainError.jianyingImportFailed(
                    reason: "无法读取剪映主索引 root_meta_info.json（可能正被剪映占用），已中止写入以保护原有草稿：\(error.localizedDescription)"
                )
            }
            guard let parsed = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any],
                  parsed["all_draft_store"] is [[String: Any]] else {
                throw PaperCutDomainError.jianyingImportFailed(
                    reason: "剪映主索引 root_meta_info.json 解析异常或格式不完整，已拒绝覆写以保护你原有的全部剪映草稿。"
                )
            }
            // 覆写前保留安全备份，杜绝极端断电/锁冲突引发草稿列表丢失
            let backupURL = draftRootURL.appendingPathComponent("root_meta_info.papercut.bak")
            try? existingData.write(to: backupURL, options: .atomic)
            rootDict = parsed
        }

        let newStoreEntry: [String: Any] = [
            "cloud_draft_cover": false,
            "cloud_draft_sync": false,
            "draft_cloud_last_action_download": false,
            "draft_cloud_purchase_info": "",
            "draft_cloud_template_id": "",
            "draft_cloud_tutorial_info": "",
            "draft_cloud_videocut_purchase_info": "",
            "draft_cover": draftFolderURL.appendingPathComponent("draft_cover.jpg").path,
            "draft_fold_path": draftFolderURL.path,
            "draft_id": draftID,
            "draft_is_ai_shorts": false,
            "draft_is_cloud_temp_draft": false,
            "draft_is_infinite_canvas_draft": false,
            "draft_is_invisible": false,
            "draft_is_pippit_draft": false,
            "draft_is_web_article_video": false,
            "draft_json_file": draftInfoURL.path,
            "draft_name": draftName,
            "draft_new_version": "",
            "draft_root_path": draftRootURL.path,
            "draft_timeline_materials_size": 0,
            "draft_type": "",
            "draft_web_article_video_enter_from": "",
            "pippit_avatar_url": "",
            "pippit_extra_info": "",
            "pippit_id": "",
            "pippit_user_name": "",
            "streaming_edit_draft_ready": true,
            "tm_draft_cloud_completed": "",
            "tm_draft_cloud_entry_id": -1,
            "tm_draft_cloud_modified": 0,
            "tm_draft_cloud_parent_entry_id": -1,
            "tm_draft_cloud_space_id": -1,
            "tm_draft_cloud_user_id": -1,
            "tm_draft_create": nowMicroseconds,
            "tm_draft_modified": nowMicroseconds,
            "tm_draft_removed": 0,
            "tm_duration": durationUs
        ]

        var allDrafts = (rootDict["all_draft_store"] as? [[String: Any]]) ?? []
        allDrafts.removeAll { ($0["draft_fold_path"] as? String) == draftFolderURL.path }
        allDrafts.insert(newStoreEntry, at: 0)

        rootDict["all_draft_store"] = allDrafts
        let oldCount = (rootDict["draft_ids"] as? Int) ?? allDrafts.count
        rootDict["draft_ids"] = max(oldCount + 1, allDrafts.count)
        rootDict["root_path"] = draftRootURL.path

        let outData = try JSONSerialization.data(withJSONObject: rootDict, options: [.sortedKeys])
        try outData.write(to: rootMetaURL, options: .atomic)
    }

    private static func toMicroseconds(_ seconds: Double) -> Int64 {
        Int64((max(0, seconds) * microsecondsPerSecond).rounded())
    }

    private static func hexUUID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func encodePrettyJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}
