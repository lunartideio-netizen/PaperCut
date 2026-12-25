import PaperCutCore
import SwiftUI

/// 60Hz 独立播放头指针叠层：彻底解耦通栏静态波形 Canvas 与高频指针移动
private struct WaveformPlayheadOverlay: View {
    let playhead: PlayheadClock
    let duration: Double
    let canvasWidth: CGFloat
    let canvasHeight: CGFloat
    let accentColor: Color

    var body: some View {
        let ratio = duration > 0 ? min(max(0, playhead.currentTime / duration), 1) : 0
        let playX = min(max(1, CGFloat(ratio) * canvasWidth), max(1, canvasWidth - 1))

        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(accentColor)
                .frame(width: 2, height: canvasHeight)
                .offset(x: playX - 1)

            PlayheadTriangleCap()
                .fill(accentColor)
                .frame(width: 10, height: 7)
                .offset(x: playX - 5, y: 0)
        }
        .frame(width: canvasWidth, height: canvasHeight, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

private struct PlayheadTriangleCap: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 3Hz 独立播放滚动跟随器：仅订阅 playhead.scrollBucket3Hz，零干扰父视图 body
private struct WaveformScrollFollower: View {
    let playhead: PlayheadClock
    let isPlaying: Bool
    let followPlayhead: Bool
    let waveformZoom: Double
    let duration: Double
    let anchorBucketCount: Int
    let reduceMotion: Bool
    let scrollProxy: ScrollViewProxy

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: playhead.scrollBucket3Hz) { _, _ in
                guard followPlayhead, isPlaying, waveformZoom > 1.05, duration > 0 else { return }
                let progress = min(max(0, playhead.currentTime / duration), 0.999)
                let targetBucket = Int(progress * Double(anchorBucketCount))
                withAnimation(reduceMotion ? nil : .linear(duration: 0.25)) {
                    scrollProxy.scrollTo(targetBucket, anchor: .center)
                }
            }
    }
}

/// 方案 C 可折叠底部通栏波形与切点精修时间轴（静态波形与 60Hz 指针分层 + Metal 安全画布宽上限 + 无抖动拖拽）
public struct WaveformTimelineView: View {
    @Bindable var store: EditorStore
    let palette: PaperCutPalette

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var followPlayhead: Bool = true
    @State private var isDraggingSilenceEdge: Bool = false

    private static let canvasSpaceName = "PaperCutWaveformCanvasSpace"
    private static let anchorBucketCount = 120
    /// 限制在 7800pt 以内，确保 2x Retina 下始终严格低于 Metal 16,384px 单纹理上限
    private static let maxSafeCanvasWidth: CGFloat = 7800

    public init(store: EditorStore, palette: PaperCutPalette) {
        self.store = store
        self.palette = palette
    }

    public var body: some View {
        VStack(spacing: 0) {
            timelineHeader

            GeometryReader { viewport in
                let baseWidth = max(300, viewport.size.width)
                let canvasWidth = min(baseWidth * CGFloat(store.waveformZoom), Self.maxSafeCanvasWidth)
                let duration = max(0.1, store.metadata?.duration ?? 1.0)

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: true) {
                        ZStack(alignment: .topLeading) {
                            // 隐藏的水平等分锚点条（供 >1x 缩放播放时平滑跟随播放头）
                            HStack(spacing: 0) {
                                ForEach(0..<Self.anchorBucketCount, id: \.self) { bucket in
                                    Color.clear
                                        .frame(width: canvasWidth / CGFloat(Self.anchorBucketCount), height: 1)
                                        .id(bucket)
                                }
                            }

                            // 1. 静态高性能 Canvas：时间刻度 + 音频波形 + 已合并 cutRanges 切除色块（播放期零重绘）
                            Canvas { context, size in
                                drawStaticTimelineCanvas(context: &context, size: size, duration: duration)
                            }
                            .frame(width: canvasWidth, height: viewport.size.height)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.canvasSpaceName))
                                    .onChanged { gesture in
                                        guard !isDraggingSilenceEdge else { return }
                                        let ratio = min(max(0, gesture.location.x / canvasWidth), 1)
                                        store.seek(to: Double(ratio) * duration)
                                    }
                            )

                            // 2. 静音气口交互层：基于静止命名坐标系读取绝对 X，彻底杜绝动态 offset 反馈抖动
                            ForEach(store.silences) { gap in
                                silenceInteractiveOverlay(
                                    gap: gap,
                                    canvasWidth: canvasWidth,
                                    canvasHeight: viewport.size.height,
                                    totalDuration: duration
                                )
                            }

                            // 3. 独立 60Hz 播放头指针叠层
                            WaveformPlayheadOverlay(
                                playhead: store.playhead,
                                duration: duration,
                                canvasWidth: canvasWidth,
                                canvasHeight: viewport.size.height,
                                accentColor: palette.accent
                            )
                        }
                        .frame(width: canvasWidth, height: viewport.size.height)
                        .coordinateSpace(name: Self.canvasSpaceName)
                    }
                    .background(
                        WaveformScrollFollower(
                            playhead: store.playhead,
                            isPlaying: store.isPlaying,
                            followPlayhead: followPlayhead,
                            waveformZoom: store.waveformZoom,
                            duration: duration,
                            anchorBucketCount: Self.anchorBucketCount,
                            reduceMotion: reduceMotion,
                            scrollProxy: proxy
                        )
                    )
                }
            }
        }
        .frame(height: 188)
        .background(palette.surfaceElevated)
    }

    // MARK: - 顶部控制栏

    private var timelineHeader: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text("通栏波形与气口精修轴")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.inkPrimary)
                    .lineLimit(1)
                    .fixedSize()
            }

            Spacer(minLength: 8)

            if store.waveformZoom > 1.05 {
                Toggle("跟随播放头", isOn: $followPlayhead)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.inkSecondary)
                    .tint(palette.accent)
                    .fixedSize()
            }

            HStack(spacing: 6) {
                Image(systemName: "minus.magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.inkSecondary)
                Slider(value: $store.waveformZoom, in: 1.0...6.0)
                    .tint(palette.accent)
                    .frame(width: 92)
                    .controlSize(.small)
                    .accessibilityLabel("波形缩放倍数")
                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.inkSecondary)
                Text(String(format: "%.1fx", store.waveformZoom))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 32, alignment: .trailing)
            }
            .fixedSize()

            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                    store.isWaveformDrawerExpanded = false
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.down")
                    Text("收起")
                }
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(palette.inkSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(palette.controlBorder, lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("收起底部波形轴")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
    }

    // MARK: - 静态 Canvas 绘制核心（零读取 playhead.currentTime，播放期间完全不触发重绘）

    private func drawStaticTimelineCanvas(
        context: inout GraphicsContext,
        size: CGSize,
        duration: Double
    ) {
        let rulerH: CGFloat = 20
        let trackTop = rulerH
        let trackHeight = max(20, size.height - rulerH)
        let midY = trackTop + trackHeight * 0.5

        context.fill(
            Path(CGRect(x: 0, y: trackTop, width: size.width, height: trackHeight)),
            with: .color(palette.canvasBg)
        )

        // 1. 直接绘制已归并的切除区间 cutRanges（O(C) 替代扫描全部 words）
        for cut in store.cutRanges {
            let x1 = CGFloat(cut.start / duration) * size.width
            let x2 = CGFloat(cut.end / duration) * size.width
            let rect = CGRect(x: x1, y: trackTop, width: max(2, x2 - x1), height: trackHeight)
            context.fill(Path(rect), with: .color(palette.accent.opacity(0.16)))
        }

        // 2. 绘制音频波形包络
        if let wf = store.waveform, !wf.peaks.isEmpty {
            let barStepPx: CGFloat = 2.5
            let barCount = max(60, Int(size.width / barStepPx))
            for idx in 0..<barCount {
                let norm = Double(idx) / Double(barCount)
                let sampleIdx = min(wf.peaks.count - 1, Int(norm * Double(wf.peaks.count)))
                let amp = CGFloat(wf.peaks[sampleIdx])
                let barH = max(2, amp * trackHeight * 0.82)
                let x = CGFloat(idx) * barStepPx
                let barRect = CGRect(x: x, y: midY - barH * 0.5, width: 1.6, height: barH)
                context.fill(Path(barRect), with: .color(palette.inkPrimary.opacity(0.76)))
            }
        }

        // 3. 顶部刻度线与秒数标记
        let approxStepSec = max(1.0, round(duration / max(6.0, Double(size.width / 110.0))))
        var tickSec: Double = 0
        while tickSec <= duration {
            let x = CGFloat(tickSec / duration) * size.width
            let tickPath = Path(CGRect(x: x, y: rulerH - 6, width: 1, height: 6))
            context.fill(tickPath, with: .color(palette.inkMuted))
            let label = Text(TimecodeFormatter.mmss(tickSec))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(palette.inkMuted)
            context.draw(label, at: CGPoint(x: x + 22, y: 9))
            tickSec += approxStepSec
        }

        context.fill(
            Path(CGRect(x: 0, y: rulerH - 1, width: size.width, height: 1)),
            with: .color(palette.hairline)
        )
    }

    // MARK: - 静音段可视化遮罩与无抖动左右缓冲拖拽手柄

    @ViewBuilder
    private func silenceInteractiveOverlay(
        gap: SilenceGap,
        canvasWidth: CGFloat,
        canvasHeight: CGFloat,
        totalDuration: Double
    ) -> some View {
        let rulerH: CGFloat = 20
        let trackH = max(20, canvasHeight - rulerH)
        let xStart = CGFloat(gap.effectiveStart / totalDuration) * canvasWidth
        let xEnd = CGFloat(gap.effectiveEnd / totalDuration) * canvasWidth
        let width = max(4, xEnd - xStart)

        ZStack(alignment: .leading) {
            Rectangle()
                .fill(gap.isCut ? palette.accent.opacity(0.22) : palette.inkMuted.opacity(0.10))
                .overlay(alignment: .top) {
                    if width > 38 {
                        Text(gap.isCut ? "切 \(String(format: "%.1fs", gap.cutDuration))" : "留")
                            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(gap.isCut ? palette.accentText : palette.inkSecondary)
                            .padding(.top, 4)
                    }
                }
                .onTapGesture {
                    store.toggleSilenceGap(id: gap.id)
                }

            if gap.isCut && width >= 10 {
                Rectangle()
                    .fill(palette.accent)
                    .frame(width: 2.5, height: trackH)
                    .contentShape(Rectangle().inset(by: -6))
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.canvasSpaceName))
                            .onChanged { drag in
                                if !isDraggingSilenceEdge {
                                    isDraggingSilenceEdge = true
                                    store.beginInteractiveEditUndoSession()
                                }
                                let clampedX = min(max(0, drag.location.x), canvasWidth)
                                let newTime = Double(clampedX / canvasWidth) * totalDuration
                                store.adjustSilenceBoundary(id: gap.id, newEffectiveStart: newTime)
                            }
                            .onEnded { _ in
                                isDraggingSilenceEdge = false
                                store.commitInteractiveEditUndoSession()
                            }
                    )
            }

            if gap.isCut && width >= 10 {
                Rectangle()
                    .fill(palette.accent)
                    .frame(width: 2.5, height: trackH)
                    .offset(x: width - 2.5)
                    .contentShape(Rectangle().inset(by: -6))
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.canvasSpaceName))
                            .onChanged { drag in
                                if !isDraggingSilenceEdge {
                                    isDraggingSilenceEdge = true
                                    store.beginInteractiveEditUndoSession()
                                }
                                let clampedX = min(max(0, drag.location.x), canvasWidth)
                                let newTime = Double(clampedX / canvasWidth) * totalDuration
                                store.adjustSilenceBoundary(id: gap.id, newEffectiveEnd: newTime)
                            }
                            .onEnded { _ in
                                isDraggingSilenceEdge = false
                                store.commitInteractiveEditUndoSession()
                            }
                    )
            }
        }
        .frame(width: width, height: trackH)
        .offset(x: xStart, y: rulerH)
    }
}
