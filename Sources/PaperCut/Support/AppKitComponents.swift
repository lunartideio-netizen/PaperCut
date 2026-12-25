import AppKit
import AVFoundation
import SwiftUI

/// 纯净零控制栏的 AVPlayerLayer 画布（透明底色无缝融入监视器卡片，杜绝色差接缝与原生浮层遮挡）
public struct VideoMonitorSurface: NSViewRepresentable {
    public let player: AVPlayer

    public init(player: AVPlayer) {
        self.player = player
    }

    public func makeNSView(context: Context) -> PlayerContainerNSView {
        let view = PlayerContainerNSView()
        view.playerLayer.player = player
        return view
    }

    public func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

public final class PlayerContainerNSView: NSView {
    public let playerLayer = AVPlayerLayer()

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

/// 精准捕获 SwiftUI 主窗口 NSWindow 引用（避免误伤 Settings 窗口标题栏或错误拦截弹窗按键）
public struct MainWindowAccessor: NSViewRepresentable {
    public let onResolve: (NSWindow) -> Void

    public init(onResolve: @escaping (NSWindow) -> Void) {
        self.onResolve = onResolve
    }

    public func makeNSView(context: Context) -> WindowResolverNSView {
        let view = WindowResolverNSView()
        view.onResolve = onResolve
        return view
    }

    public func updateNSView(_ nsView: WindowResolverNSView, context: Context) {
        nsView.onResolve = onResolve
        if let win = nsView.window {
            onResolve(win)
        }
    }
}

public final class WindowResolverNSView: NSView {
    public var onResolve: ((NSWindow) -> Void)?

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let win = window {
            onResolve?(win)
        }
    }
}

/// 流式手稿布局（带 Layout Cache 避免 sizeThatFits + placeSubviews 双倍重复测量）
public struct ManuscriptFlowLayout: Layout {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat

    public struct CacheData {
        var sizes: [CGSize] = []
    }

    public init(horizontalSpacing: CGFloat = 3, verticalSpacing: CGFloat = 9) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func makeCache(subviews: Subviews) -> CacheData {
        CacheData(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    public func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData
    ) -> CGSize {
        if cache.sizes.count != subviews.count {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        let maxWidth = proposal.width ?? 640
        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for size in cache.sizes {
            if cursorX > 0 && cursorX + size.width > maxWidth {
                cursorX = 0
                cursorY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            cursorX += size.width + horizontalSpacing
            usedWidth = max(usedWidth, min(maxWidth, cursorX))
        }

        return CGSize(width: maxWidth.isFinite ? maxWidth : usedWidth, height: cursorY + rowHeight)
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout CacheData
    ) {
        if cache.sizes.count != subviews.count {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        var cursorX = bounds.minX
        var cursorY = bounds.minY
        var rowHeight: CGFloat = 0

        for (idx, subview) in subviews.enumerated() {
            let size = cache.sizes[idx]
            if cursorX > bounds.minX && cursorX + size.width > bounds.maxX {
                cursorX = bounds.minX
                cursorY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: cursorX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            rowHeight = max(rowHeight, size.height)
            cursorX += size.width + horizontalSpacing
        }
    }
}
