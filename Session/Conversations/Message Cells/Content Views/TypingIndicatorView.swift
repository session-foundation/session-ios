// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import UIKit
import SessionUIKit
import SessionUtilitiesKit

@objc class TypingIndicatorView: UIStackView {
    // This represents the spacing between the dots
    // _at their max size_.
    private let kDotMaxHSpacing: CGFloat = 3

    @objc
    public static let kMinRadiusPt: CGFloat = 6
    @objc
    public static let kMaxRadiusPt: CGFloat = 8

    private let dot1 = DotView(dotType: .dotType1)
    private let dot2 = DotView(dotType: .dotType2)
    private let dot3 = DotView(dotType: .dotType3)

    @available(*, unavailable, message:"use other constructor instead.")
    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @available(*, unavailable, message:"use other constructor instead.")
    override init(frame: CGRect) {
        fatalError("init(frame:) has not been implemented")
    }

    @objc
    public init() {
        super.init(frame: .zero)

        // init(arrangedSubviews:...) is not a designated initializer.
        for dot in dots() {
            addArrangedSubview(dot)
        }

        self.axis = .horizontal
        self.spacing = kDotMaxHSpacing
        self.alignment = .center

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didBecomeActive),
            name: .sessionDidBecomeActive,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        animationsObservationTask?.cancel()
    }
    
    override func didMoveToWindow() {
        super.didMoveToWindow()
        
        // CoreAnimation animations are stopped when a view is taken off screen, so ensure animations
        // are restored if necessary
        if window != nil && isAnimating {
            startAnimation()
        }
    }

    // MARK: - Notifications

    @objc func didBecomeActive() {
        Log.assertOnMainThread()

        // CoreAnimation animations are stopped in the background, so ensure
        // animations are restored if necessary.
        if isAnimating {
            startAnimation()
        }
    }

    // MARK: -

    @objc
    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        return CGSize(width: TypingIndicatorView.kMaxRadiusPt * 3 + kDotMaxHSpacing * 2, height: TypingIndicatorView.kMaxRadiusPt)
    }

    private func dots() -> [DotView] {
        return [dot1, dot2, dot3]
    }

    private var isAnimating = false
    
    /// Held rather than a copy of the flag's value, so the restarts on moving back on screen and on returning to
    /// the foreground read what the flag says now. CoreAnimation drops layer animations on those events, so each
    /// is a fresh decision about whether to animate. A theme change restarts each dot with the value it last
    /// drew with, which the flag observation below keeps current while the indicator is shown.
    private var dependencies: Dependencies?
    private var animationsObservationTask: Task<Void, Never>?

    public func startAnimation(using dependencies: Dependencies) {
        self.dependencies = dependencies
        
        observeAnimationsFeature(using: dependencies)
        startAnimation()
    }

    private func startAnimation() {
        isAnimating = true
        
        /// Defaults to animating: an indicator shown before any caller supplied `Dependencies` should look
        /// like itself rather than silently freeze.
        let animated: Bool = (dependencies.map { $0[feature: .animationsEnabled] } ?? true)

        for dot in dots() {
            dot.show(animated: animated)
        }
    }
    
    /// Re-render when `animationsEnabled` is toggled while the indicator is already on screen.
    ///
    /// Deliberately observed by the view rather than by an owning view model: every place the indicator
    /// appears would otherwise need to know about a flag that only affects how this view draws itself, and
    /// two of the three are cells the view model does not rebuild on a feature change.
    private func observeAnimationsFeature(using dependencies: Dependencies) {
        guard animationsObservationTask == nil else { return }
        
        animationsObservationTask = Task { [weak self, observationManager = dependencies[singleton: .observationManager]] in
            let stream: AsyncStream<ObservedEvent> = await observationManager.observe(.feature(.animationsEnabled))
            
            for await _ in stream {
                await MainActor.run {
                    /// Only while shown — a hidden indicator picks the new value up when it is next shown,
                    /// and re-rendering a hidden one would draw dots the caller has hidden.
                    guard let self: TypingIndicatorView = self, self.isAnimating else { return }
                    
                    self.startAnimation()
                }
            }
        }
    }

    public func stopAnimation() {
        isAnimating = false

        for dot in dots() {
            dot.hide()
        }
    }

    private enum DotType {
        case dotType1
        case dotType2
        case dotType3
    }

    private class DotView: UIView {
        private let dotType: DotType
        private let shapeLayer = CAShapeLayer()
        private var baseColor: UIColor = .white
        private var isShowing: Bool = false
        private var animated: Bool = true

        @available(*, unavailable, message:"use other constructor instead.")
        required init?(coder aDecoder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        @available(*, unavailable, message:"use other constructor instead.")
        override init(frame: CGRect) {
            fatalError("init(frame:) has not been implemented")
        }

        init(dotType: DotType) {
            self.dotType = dotType

            super.init(frame: .zero)

            set(.width, to: kMaxRadiusPt)
            set(.height, to: kMaxRadiusPt)

            layer.addSublayer(shapeLayer)
            
            /// Keyed off whether the dot is on show rather than whether a layer animation is attached: with
            /// animation suppressed there are no animation keys, and the colour still has to follow the theme.
            ThemeManager.onThemeChange(observer: self) { [weak self] _, _, resolve in
                guard self?.isShowing == true else { return }
                
                self?.baseColor = (resolve(.messageBubble_incomingText) ?? .white)
                self?.show(animated: (self?.animated ?? true))
            }
        }

        // stringlint:ignore_contents
        fileprivate func show(animated: Bool) {
            hide()
            
            isShowing = true
            self.animated = animated

            let timeIncrement: CFTimeInterval = 0.15
            var colorValues = [CGColor]()
            var pathValues = [CGPath]()
            var keyTimes = [CFTimeInterval]()
            var animationDuration: CFTimeInterval = 0

            let addDotKeyFrame = { [baseColor] (keyFrameTime: CFTimeInterval, progress: CGFloat) in
                let dotColor = baseColor.withAlphaComponent(progress.clamp01().lerp(0.4, 1.0))
                colorValues.append(dotColor.cgColor)
                let radius = progress.clamp01().lerp(TypingIndicatorView.kMinRadiusPt, TypingIndicatorView.kMaxRadiusPt)
                let margin = (TypingIndicatorView.kMaxRadiusPt - radius) * 0.5
                let bezierPath = UIBezierPath(ovalIn: CGRect(x: margin, y: margin, width: radius, height: radius))
                pathValues.append(bezierPath.cgPath)

                keyTimes.append(keyFrameTime)
                animationDuration = max(animationDuration, keyFrameTime)
            }

            // All animations in the group apparently need to have the same number
            // of keyframes, and use the same timing.
            switch dotType {
            case .dotType1:
                addDotKeyFrame(0 * timeIncrement, 0.0)
                addDotKeyFrame(1 * timeIncrement, 0.5)
                addDotKeyFrame(2 * timeIncrement, 1.0)
                addDotKeyFrame(3 * timeIncrement, 0.5)
                addDotKeyFrame(4 * timeIncrement, 0.0)
                addDotKeyFrame(5 * timeIncrement, 0.0)
                addDotKeyFrame(6 * timeIncrement, 0.0)
                addDotKeyFrame(10 * timeIncrement, 0.0)
                break
            case .dotType2:
                addDotKeyFrame(0 * timeIncrement, 0.0)
                addDotKeyFrame(1 * timeIncrement, 0.0)
                addDotKeyFrame(2 * timeIncrement, 0.5)
                addDotKeyFrame(3 * timeIncrement, 1.0)
                addDotKeyFrame(4 * timeIncrement, 0.5)
                addDotKeyFrame(5 * timeIncrement, 0.0)
                addDotKeyFrame(6 * timeIncrement, 0.0)
                addDotKeyFrame(10 * timeIncrement, 0.0)
                break
            case .dotType3:
                addDotKeyFrame(0 * timeIncrement, 0.0)
                addDotKeyFrame(1 * timeIncrement, 0.0)
                addDotKeyFrame(2 * timeIncrement, 0.0)
                addDotKeyFrame(3 * timeIncrement, 0.5)
                addDotKeyFrame(4 * timeIncrement, 1.0)
                addDotKeyFrame(5 * timeIncrement, 0.5)
                addDotKeyFrame(6 * timeIncrement, 0.0)
                addDotKeyFrame(10 * timeIncrement, 0.0)
                break
            }

            /// The layer owns no path or fill of its own — both exist only as key frames — so suppressing the
            /// animation without this would leave the dot drawing nothing at all, which is a different screen
            /// rather than a still one. The first key frame is the resting state every dot starts and ends on,
            /// and is the same for all three, so the row renders as three settled dots.
            guard animated else {
                shapeLayer.path = pathValues.first
                shapeLayer.fillColor = colorValues.first
                return
            }
            
            let makeAnimation: (String, [Any]) -> CAKeyframeAnimation = { (keyPath, values) in
                let animation = CAKeyframeAnimation()
                animation.keyPath = keyPath
                animation.values = values
                animation.duration = animationDuration
                return animation
            }

            let groupAnimation = CAAnimationGroup()
            groupAnimation.animations = [
                makeAnimation("fillColor", colorValues),
                makeAnimation("path", pathValues)
            ]
            groupAnimation.duration = animationDuration
            groupAnimation.repeatCount = MAXFLOAT

            shapeLayer.add(groupAnimation, forKey: UUID().uuidString)
        }

        fileprivate func hide() {
            isShowing = false
            shapeLayer.removeAllAnimations()
            /// Cleared explicitly: a suppressed dot leaves them set, and they would otherwise keep drawing a
            /// dot the caller has just hidden.
            shapeLayer.path = nil
            shapeLayer.fillColor = nil
        }
    }
}
