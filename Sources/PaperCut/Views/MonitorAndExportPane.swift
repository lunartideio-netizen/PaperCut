import AppKit
import PaperCutCore
import SwiftUI

/// 方案 A 右侧 40%：深焦炭褐自适应大画布视频监视器 + 紧凑波形条 + 极简剪映状态栏（未导出时零废话占高）
public struct MonitorAndExportPane: View {
    @Bindable var store: EditorStore
    let palette: PaperCutPalette

    private let rates: [Float] = [1.0, 1.25, 1.5, 2.0]

    public init(store: EditorStore, palette: PaperCutPalette) {
        self.store = store
        self.palette = palette
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            videoMonitorCard
                .layoutPriority(1)

            transportControlBar

            miniWaveformCard

            exportHandoffSection
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.monitorBg)
    }

    // MARK: - 1. 自适应纵向撑满的视频预览画布 + 实时字幕叠层

    private var videoMonitorCard: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(hex: 0x17110E))

            if let meta = store.metadata {
                if meta.hasVideoTrack {
                    VideoMonitorSurface(player: store.player)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(palette.accent)
                        Text("纯音频口播素材")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.monitorMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if let sub = store.activeSubtitlePreviewText, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xFAF7F1))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 5))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                }
            }
        }
        .frame(minHeight: 220, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - 2. 播放控制与自动跳过开关

    private var transportControlBar: some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                Button {
                    store.skip(by: -3)
                } label: {
                    Image(systemName: "gobackward.3")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.monitorText)
                .help("后退 3 秒")

                Button {
                    store.togglePlayPause()
                } label: {
                    Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(hex: 0xFAF7F1))
                        .frame(width: 34, height: 34)
                        .background(palette.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .help("播放 / 暂停 (Space)")

                Button {
                    store.skip(by: 3)
                } label: {
                    Image(systemName: "goforward.3")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.monitorText)
                .help("前进 3 秒")

                Text("\(TimecodeFormatter.precise(store.currentTime)) / \(TimecodeFormatter.mmss(store.metadata?.duration ?? 0))")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.monitorMuted)

                Spacer()

                Menu {
                    ForEach(rates, id: \.self) { r in
                        Button(String(format: "%.2gx 倍速", r)) {
                            store.setPlaybackRate(r)
                        }
                    }
                } label: {
                    Text(String(format: "%.2gx", store.playbackRate))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(palette.monitorText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.monitorCard, in: RoundedRectangle(cornerRadius: 5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            HStack {
                Toggle(isOn: $store.skipCutsInPreview) {
                    Text("预览自动跳过已删段")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.monitorMuted)
                }
                .toggleStyle(.checkbox)
                .tint(palette.accent)

                Spacer()

                Text("预计成片 \(TimecodeFormatter.mmss(store.roughCutDuration))")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.accent)
            }
        }
    }

    // MARK: - 3. 紧凑全局切点迷你波形条

    private var miniWaveformCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("全局切点分布")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.monitorMuted)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        store.isWaveformDrawerExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.isWaveformDrawerExpanded ? "rectangle.bottomhalf.filled" : "waveform.path.ecg.rectangle")
                        Text(store.isWaveformDrawerExpanded ? "收起波形轴 (W)" : "展开波形轴 (W)")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
            }

            GeometryReader { geo in
                Canvas { context, size in
                    guard let wf = store.waveform, wf.totalDuration > 0, !wf.peaks.isEmpty else { return }

                    for cut in store.cutRanges {
                        let x1 = CGFloat(cut.start / wf.totalDuration) * size.width
                        let x2 = CGFloat(cut.end / wf.totalDuration) * size.width
                        let rect = CGRect(x: x1, y: 0, width: max(1.5, x2 - x1), height: size.height)
                        context.fill(Path(rect), with: .color(Color(hex: 0xD9541E, opacity: 0.30)))
                    }

                    let barCount = max(40, Int(size.width / 3))
                    let step = max(1, wf.peaks.count / barCount)
                    let midY = size.height * 0.5

                    for b in 0..<barCount {
                        let sampleIdx = min(wf.peaks.count - 1, b * step)
                        let amp = CGFloat(wf.peaks[sampleIdx])
                        let barH = max(2, amp * (size.height * 0.84))
                        let x = (CGFloat(b) / CGFloat(barCount)) * size.width
                        let barRect = CGRect(x: x, y: midY - barH * 0.5, width: 1.8, height: barH)
                        context.fill(Path(roundedRect: barRect, cornerRadius: 0.9), with: .color(Color(hex: 0xF3EFE6, opacity: 0.78)))
                    }

                    let playX = CGFloat(store.currentTime / wf.totalDuration) * size.width
                    let needle = CGRect(x: min(max(0, playX - 1), size.width - 2), y: 0, width: 2, height: size.height)
                    context.fill(Path(needle), with: .color(Color(hex: 0xD9541E)))
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard let total = store.metadata?.duration, geo.size.width > 0 else { return }
                            let ratio = min(max(0, value.location.x / geo.size.width), 1)
                            store.seek(to: Double(ratio) * total)
                        }
                )
            }
            .frame(height: 42)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(palette.monitorCard, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - 4. 极简剪映状态行（平时仅单行，仅在导入/另存后才展开结果卡片）

    private var exportHandoffSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    _ = store.promptChooseJianyingDraftRoot()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.resolvedJianyingDraftRoot != nil ? Color(hex: 0x4E9A59) : palette.accent)
                            .frame(width: 6, height: 6)
                        Text(store.resolvedJianyingDraftRoot != nil ? "剪映草稿库已连接" : "点击指定剪映草稿库")
                            .lineLimit(1)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(palette.monitorMuted)
                }
                .buttonStyle(.plain)
                .help(
                    store.resolvedJianyingDraftRoot.map { "当前剪映草稿库：\($0.path)（点击可更换）" }
                        ?? "点击手动指定 com.lveditor.draft 文件夹"
                )

                Spacer()
            }

            if let draft = store.lastJianyingDraft {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已导入剪映草稿「\(draft.draftName)」")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.monitorText)
                            .lineLimit(1)
                        Text("主轨 \(draft.clipCount) 段无损切片 · \(draft.subtitleCount) 条原生字幕 · 省 \(draft.savedPercentage)%")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.monitorMuted)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("打开剪映") {
                        store.openJianyingApp()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xFAF7F1))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 6))
                    .buttonStyle(.plain)

                    Button {
                        store.revealInFinder(draft.draftFolderURL)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.monitorMuted)
                    }
                    .buttonStyle(.plain)
                    .help("在访达 (Finder) 中查看该剪映草稿目录")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(palette.monitorCard, in: RoundedRectangle(cornerRadius: 9))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(palette.accentBorder, lineWidth: 1)
                )
            }

            if store.isExporting {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("正在硬件编码另存粗剪视频与 SRT…")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.monitorText)
                            .lineLimit(1)
                        Spacer()
                        Button("取消") {
                            store.cancelExport()
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .buttonStyle(.plain)
                    }
                    ProgressView(value: store.exportProgress)
                        .tint(palette.accent)
                }
                .padding(12)
                .background(palette.monitorCard, in: RoundedRectangle(cornerRadius: 9))
            } else if let artifacts = store.lastExportArtifacts {
                VStack(alignment: .leading, spacing: 7) {
                    draggableFileCard(
                        icon: "film",
                        title: artifacts.videoURL.lastPathComponent,
                        subtitle: "粗剪成片 · \(TimecodeFormatter.mmss(artifacts.exportedDuration))",
                        fileURL: artifacts.videoURL
                    )

                    draggableFileCard(
                        icon: "captions.bubble.fill",
                        title: artifacts.srtURL.lastPathComponent,
                        subtitle: "对齐字幕 · \(store.subtitleCues.count) 条",
                        fileURL: artifacts.srtURL
                    )
                }
            }
        }
    }

    private func draggableFileCard(icon: String, title: String, subtitle: String, fileURL: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(palette.monitorMuted)

            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.monitorText)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.monitorMuted)
            }

            Spacer()

            Button {
                store.revealInFinder(fileURL)
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.monitorMuted)
            }
            .buttonStyle(.plain)
            .help("在访达 (Finder) 中显示")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(palette.monitorCard, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(palette.accentBorder, lineWidth: 1)
        )
        .onDrag {
            NSItemProvider(object: fileURL as NSURL)
        }
    }
}
