import SwiftUI
import UIKit

struct TrackpadRepresentable: UIViewRepresentable {
    var sensitivity: Double
    var invertScroll: Bool
    var isDragLocked: Bool

    var onMove: (Int, Int) -> Void
    var onScroll: (Int) -> Void
    var onLeftClick: () -> Void
    var onRightClick: () -> Void
    var onTouchGlowChanged: ((CGPoint?) -> Void)? = nil

    func makeUIView(context: Context) -> TrackpadCanvasView {
        let view = TrackpadCanvasView()
        applyProperties(to: view)
        return view
    }

    func updateUIView(_ uiView: TrackpadCanvasView, context: Context) {
        applyProperties(to: uiView)
    }

    private func applyProperties(to view: TrackpadCanvasView) {
        view.sensitivity = sensitivity
        view.invertScroll = invertScroll
        view.isDragLocked = isDragLocked
        view.onMove = onMove
        view.onScroll = onScroll
        view.onLeftClick = onLeftClick
        view.onRightClick = onRightClick
        view.onTouchGlowChanged = onTouchGlowChanged
    }
}

/// 原生 UIKit 多指触控板视图：
/// - 单指滑动：带速度平滑加速曲线与亚像素余数累加的实时相对移动
/// - 单指轻点：左键单击
/// - 双指轻点：右键单击
/// - 双指上下滑动：平滑滚轮滚动
final class TrackpadCanvasView: UIView {
    var sensitivity: Double = 1.4
    var invertScroll: Bool = false
    var isDragLocked: Bool = false {
        didSet {
            if oldValue != isDragLocked {
                setNeedsDisplay()
            }
        }
    }

    var onMove: ((Int, Int) -> Void)?
    var onScroll: ((Int) -> Void)?
    var onLeftClick: (() -> Void)?
    var onRightClick: (() -> Void)?
    var onTouchGlowChanged: ((CGPoint?) -> Void)?
    private var lastGlowNotifyTimestamp: TimeInterval = 0

    private enum GesturePhase {
        case idle
        case singleFinger
        case twoFinger
        case cooldown
    }

    private var phase: GesturePhase = .idle
    private var activeTouches: Set<UITouch> = []
    private var maxTouchCountInSession: Int = 0
    private var sessionStartTime: TimeInterval = 0

    // 单指追踪状态
    private var primaryTouch: UITouch?
    private var primaryStartLocation: CGPoint = .zero
    private var lastSingleLocation: CGPoint = .zero
    private var lastMoveTimestamp: TimeInterval = 0
    private var hasMovedBeyondTap: Bool = false

    // 双指追踪状态
    private var twoFingerStartCenter: CGPoint = .zero
    private var lastTwoFingerCenter: CGPoint = .zero
    private var hasScrolledBeyondTap: Bool = false

    // 亚像素余数累加器（防止慢滑或慢滚丢帧）与机械棘轮触感位移累计
    private var moveAccumX: Double = 0
    private var moveAccumY: Double = 0
    private var scrollAccumY: Double = 0
    private var scrollHapticAccumPts: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isExclusiveTouch = true
        contentMode = .redraw
        HapticManager.shared.prepareAll()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.setNeedsDisplay()
        }
    }

    // MARK: - 轻量化触控视觉点绘制（自动响应浅色 / 深色系统外观）

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark

        // 柔和点阵纹理：深色为中性暗灰（纯黑炭底无蓝偏），浅色为极浅冷灰
        let spacing: CGFloat = 21
        let dotColor = isDark
            ? UIColor(white: 1.0, alpha: 0.13).cgColor
            : UIColor(red: 0.24, green: 0.32, blue: 0.46, alpha: 0.17).cgColor
        ctx.setFillColor(dotColor)
        var y: CGFloat = spacing
        while y < rect.height - 12 {
            var x: CGFloat = spacing
            while x < rect.width - 12 {
                ctx.fillEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                x += spacing
            }
            y += spacing
        }

        // 实时绘制当前手指接触点的微光反馈：深色为柔和冷白/极淡冰蓝，浅色为清晰深海青蓝
        let glowBase: UIColor
        if isDark {
            glowBase = isDragLocked
                ? UIColor(red: 0.56, green: 0.54, blue: 1.0, alpha: 1.0)
                : UIColor(red: 0.88, green: 0.94, blue: 1.0, alpha: 1.0)
        } else {
            glowBase = isDragLocked
                ? UIColor(red: 0.30, green: 0.35, blue: 0.88, alpha: 1.0)
                : UIColor(red: 0.04, green: 0.50, blue: 0.84, alpha: 1.0)
        }

        let fillAlpha: CGFloat = isDark ? 0.12 : 0.18
        let strokeAlpha: CGFloat = isDark ? 0.78 : 0.82

        for touch in activeTouches {
            let p = touch.location(in: self)
            let outerRect = CGRect(x: p.x - 28, y: p.y - 28, width: 56, height: 56)
            ctx.setFillColor(glowBase.withAlphaComponent(fillAlpha).cgColor)
            ctx.fillEllipse(in: outerRect)

            let ringRect = CGRect(x: p.x - 24, y: p.y - 24, width: 48, height: 48)
            ctx.setStrokeColor(glowBase.withAlphaComponent(strokeAlpha).cgColor)
            ctx.setLineWidth(1.6)
            ctx.strokeEllipse(in: ringRect)
        }
    }

    // MARK: - 原生多指触摸状态机

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = event?.timestamp ?? ProcessInfo.processInfo.systemUptime
        let wasEmpty = activeTouches.isEmpty

        for t in touches {
            activeTouches.insert(t)
        }

        if wasEmpty {
            sessionStartTime = now
            maxTouchCountInSession = activeTouches.count
            hasMovedBeyondTap = false
            hasScrolledBeyondTap = false
            moveAccumX = 0
            moveAccumY = 0
            scrollAccumY = 0
            scrollHapticAccumPts = 0
            HapticManager.shared.prepareAll()
        } else {
            maxTouchCountInSession = max(maxTouchCountInSession, activeTouches.count)
        }

        if activeTouches.count == 1 && phase == .idle {
            let t = activeTouches.first!
            let loc = t.location(in: self)
            primaryTouch = t
            primaryStartLocation = loc
            lastSingleLocation = loc
            lastMoveTimestamp = now
            phase = .singleFinger
        } else if activeTouches.count == 2 && (phase == .idle || phase == .singleFinger) {
            let center = centroid(of: activeTouches)
            twoFingerStartCenter = center
            lastTwoFingerCenter = center
            scrollAccumY = 0
            scrollHapticAccumPts = 0
            HapticManager.shared.prepareScroll()
            phase = .twoFinger
        } else if activeTouches.count > 2 {
            phase = .cooldown
        }

        notifyTouchGlow(now: now, force: true)
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = event?.timestamp ?? ProcessInfo.processInfo.systemUptime

        switch phase {
        case .singleFinger:
            guard let t = primaryTouch, activeTouches.contains(t) else { break }
            let loc = t.location(in: self)
            let rawDX = Double(loc.x - lastSingleLocation.x)
            let rawDY = Double(loc.y - lastSingleLocation.y)
            let dt = max(now - lastMoveTimestamp, 0.004)

            lastSingleLocation = loc
            lastMoveTimestamp = now

            let distFromStart = hypot(Double(loc.x - primaryStartLocation.x), Double(loc.y - primaryStartLocation.y))
            if distFromStart > 8.0 {
                hasMovedBeyondTap = true
            }

            if rawDX != 0 || rawDY != 0 {
                applyAcceleratedMove(rawDX: rawDX, rawDY: rawDY, dt: dt)
            }

        case .twoFinger:
            guard activeTouches.count == 2 else { break }
            let center = centroid(of: activeTouches)
            let deltaY = Double(center.y - lastTwoFingerCenter.y)
            lastTwoFingerCenter = center

            let distFromStart = hypot(
                Double(center.x - twoFingerStartCenter.x),
                Double(center.y - twoFingerStartCenter.y)
            )
            if distFromStart > 10.0 {
                hasScrolledBeyondTap = true
            }

            if abs(deltaY) > 0.01 {
                applySmoothScroll(deltaY: deltaY)
            }

        case .idle, .cooldown:
            break
        }

        notifyTouchGlow(now: now, force: false)
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = event?.timestamp ?? ProcessInfo.processInfo.systemUptime
        let elapsed = now - sessionStartTime

        for t in touches {
            activeTouches.remove(t)
        }

        if activeTouches.isEmpty {
            // 全部手指已离开，判定轻点手势
            if maxTouchCountInSession == 1 && phase == .singleFinger && !hasMovedBeyondTap && elapsed < 0.25 {
                HapticManager.shared.tapLeftClick()
                onLeftClick?()
            } else if maxTouchCountInSession == 2 && (phase == .twoFinger || phase == .cooldown) && !hasScrolledBeyondTap && elapsed < 0.32 {
                HapticManager.shared.tapRightClick()
                onRightClick?()
            }
            resetSession()
        } else {
            // 例如双指操作抬起一根手指，剩余手指进入冷却态，避免误触发单指滑动/点击
            if phase == .twoFinger {
                phase = .cooldown
            }
        }

        notifyTouchGlow(now: now, force: true)
        setNeedsDisplay()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            activeTouches.remove(t)
        }
        if activeTouches.isEmpty {
            resetSession()
        } else {
            phase = .cooldown
        }
        notifyTouchGlow(now: ProcessInfo.processInfo.systemUptime, force: true)
        setNeedsDisplay()
    }

    private func notifyTouchGlow(now: TimeInterval, force: Bool) {
        guard let callback = onTouchGlowChanged else { return }
        if activeTouches.isEmpty {
            lastGlowNotifyTimestamp = 0
            callback(nil)
            return
        }
        // 限制环境光晕同步频率约 30Hz，避免影响高频 120Hz 手势上报
        if !force && (now - lastGlowNotifyTimestamp) < 0.033 {
            return
        }
        lastGlowNotifyTimestamp = now
        let width = max(bounds.width, 1)
        let height = max(bounds.height, 1)
        let center = centroid(of: activeTouches)
        let nx = min(max(center.x / width, 0), 1)
        let ny = min(max(center.y / height, 0), 1)
        callback(CGPoint(x: nx, y: ny))
    }

    // MARK: - 平滑加速曲线与滚轮映射

    private func applyAcceleratedMove(rawDX: Double, rawDY: Double, dt: Double) {
        let distance = hypot(rawDX, rawDY)
        let speed = distance / dt // pt / s

        // 慢滑（< 90 pt/s）保持精准微调，中高速平滑指数加速实现轻松跨屏
        let normalizedSpeed = min(max(speed - 35.0, 0.0) / 850.0, 2.2)
        let accelGain = 0.72 + 1.85 * pow(normalizedSpeed, 1.18)
        let totalScale = sensitivity * accelGain * 1.15

        moveAccumX += rawDX * totalScale
        moveAccumY += rawDY * totalScale

        let sendX = Int(moveAccumX.rounded(.towardZero))
        let sendY = Int(moveAccumY.rounded(.towardZero))

        if sendX != 0 || sendY != 0 {
            moveAccumX -= Double(sendX)
            moveAccumY -= Double(sendY)
            onMove?(sendX, sendY)
        }
    }

    private func applySmoothScroll(deltaY: Double) {
        // 默认自然滚动：双指向上推（deltaY < 0）页面向下滚（Windows wheel delta < 0）
        // 反转开关开启时方向取反
        let direction = invertScroll ? -1.0 : 1.0
        let gain = 4.2 * (0.65 + 0.35 * sensitivity)
        scrollAccumY += deltaY * direction * gain

        scrollHapticAccumPts += abs(deltaY)
        if scrollHapticAccumPts >= 16.0 {
            scrollHapticAccumPts = scrollHapticAccumPts.truncatingRemainder(dividingBy: 16.0)
            HapticManager.shared.scrollDetent()
        }

        if abs(scrollAccumY) >= 6.0 {
            let sendDelta = Int(scrollAccumY.rounded(.towardZero))
            if sendDelta != 0 {
                scrollAccumY -= Double(sendDelta)
                onScroll?(sendDelta)
            }
        }
    }

    private func centroid(of touches: Set<UITouch>) -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        for t in touches {
            let p = t.location(in: self)
            sumX += p.x
            sumY += p.y
        }
        let count = CGFloat(touches.count)
        return CGPoint(x: sumX / count, y: sumY / count)
    }

    private func resetSession() {
        phase = .idle
        primaryTouch = nil
        maxTouchCountInSession = 0
        hasMovedBeyondTap = false
        hasScrolledBeyondTap = false
        moveAccumX = 0
        moveAccumY = 0
        scrollAccumY = 0
        scrollHapticAccumPts = 0
    }
}
