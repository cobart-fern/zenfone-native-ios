import SwiftUI
import UIKit
import QuartzCore

struct TouchEvent {
    var action: ZID.TouchAction
    var pointerType: UInt8 // 0 touch, 1 mouse
    var buttons: UInt8     // bit0 primary, bit1 secondary
    var xNorm: Float
    var yNorm: Float
}

/// Transparent overlay capturing finger touches and mouse hover/clicks.
/// Coordinates are normalised against the aspect-fit video rectangle.
struct TouchCaptureView: UIViewRepresentable {
    /// Video rectangle in this view's coordinate space.
    var videoRect: CGRect
    var onTouch: (TouchEvent) -> Void

    func makeUIView(context: Context) -> CaptureUIView {
        let view = CaptureUIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        // A drag that starts here must not also be delivered to views
        // underneath/around it.
        view.isExclusiveTouch = true
        view.onTouch = onTouch
        view.videoRect = videoRect
        return view
    }

    func updateUIView(_ uiView: CaptureUIView, context: Context) {
        uiView.onTouch = onTouch
        uiView.videoRect = videoRect
    }

    final class CaptureUIView: UIView {
        var onTouch: ((TouchEvent) -> Void)?
        var videoRect: CGRect = .zero

        private var activeTouch: UITouch?
        private var activePointerType: UInt8 = 0

        /// On-screen marker at the captured touch point, so window-drag
        /// verification can see whether the touch is reaching this app
        /// at all (and where). Drawn with layers, not SwiftUI state, so
        /// it costs no re-render at touch rate. Blue while dragging,
        /// red flash on cancel (iPadOS took the touch: system gesture).
        private let markerLayer = CAShapeLayer()
        private let markerDotLayer = CAShapeLayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            addHoverRecognizer()
            setupMarker()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            addHoverRecognizer()
            setupMarker()
        }

        private func setupMarker() {
            let radius: CGFloat = 16
            markerLayer.path = UIBezierPath(
                ovalIn: CGRect(x: -radius, y: -radius,
                               width: radius * 2, height: radius * 2)).cgPath
            markerLayer.fillColor = UIColor.white.withAlphaComponent(0.15).cgColor
            markerLayer.strokeColor = UIColor(
                red: 0.10, green: 0.55, blue: 0.95, alpha: 1).cgColor
            markerLayer.lineWidth = 2.5
            markerLayer.opacity = 0
            layer.addSublayer(markerLayer)

            let dotRadius: CGFloat = 3
            markerDotLayer.path = UIBezierPath(
                ovalIn: CGRect(x: -dotRadius, y: -dotRadius,
                               width: dotRadius * 2, height: dotRadius * 2)).cgPath
            markerDotLayer.fillColor = UIColor.white.cgColor
            markerDotLayer.opacity = 0
            layer.addSublayer(markerDotLayer)
        }

        private func showMarker(at point: CGPoint, cancelled: Bool = false,
                                faint: Bool = false) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            markerLayer.position = point
            markerDotLayer.position = point
            markerLayer.strokeColor = cancelled
                ? UIColor.red.cgColor
                : UIColor(red: 0.10, green: 0.55, blue: 0.95, alpha: 1).cgColor
            markerLayer.opacity = faint ? 0.45 : 1
            markerDotLayer.opacity = faint ? 0.45 : 1
            CATransaction.commit()
        }

        private func hideMarker() {
            // Fade out (implicit animation) so up/cancel is visible
            // briefly instead of vanishing between frames.
            markerLayer.opacity = 0
            markerDotLayer.opacity = 0
        }

        private func addHoverRecognizer() {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            // Never let hover recognition cancel or delay the touches
            // that carry mouse press/drag (indirectPointer touches).
            hover.cancelsTouchesInView = false
            hover.delaysTouchesBegan = false
            addGestureRecognizer(hover)
        }

        private func normalised(_ point: CGPoint) -> (Float, Float) {
            let rect = videoRect.width > 0 && videoRect.height > 0 ? videoRect : bounds
            let x = (point.x - rect.origin.x) / rect.width
            let y = (point.y - rect.origin.y) / rect.height
            return (Float(min(max(x, 0), 1)), Float(min(max(y, 0), 1)))
        }

        private func buttons(from mask: UIEvent.ButtonMask) -> UInt8 {
            var value: UInt8 = 0
            if mask.contains(.primary) { value |= 0x01 }
            if mask.contains(.secondary) { value |= 0x02 }
            return value
        }

        private func isMouse(_ touch: UITouch, event: UIEvent?) -> Bool {
            if touch.type == .indirectPointer { return true }
            if let mask = event?.buttonMask, !mask.isEmpty { return true }
            return false
        }

        private func emit(action: ZID.TouchAction, point: CGPoint,
                          pointerType: UInt8, buttons: UInt8) {
            let (x, y) = normalised(point)
            onTouch?(TouchEvent(action: action, pointerType: pointerType,
                                buttons: buttons, xNorm: x, yNorm: y))
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard activeTouch == nil, let touch = touches.first else { return }
            activeTouch = touch
            let mouse = isMouse(touch, event: event)
            activePointerType = mouse ? 1 : 0
            let btns: UInt8 = mouse ? max(buttons(from: event?.buttonMask ?? []), 0x01) : 0x01
            let point = touch.location(in: self)
            showMarker(at: point)
            emit(action: .down, point: point,
                 pointerType: activePointerType, buttons: btns)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            let btns: UInt8 = activePointerType == 1
                ? max(buttons(from: event?.buttonMask ?? []), 0x01) : 0x01
            // Send the coalesced intermediate points too: iPadOS batches
            // touch samples between display frames, and a window drag
            // tracked only at frame rate feels steppy on the Zenfone
            // side. Each packet is 60 bytes; even 240/s is negligible.
            if let coalesced = event?.coalescedTouches(for: activeTouch),
               coalesced.count > 1 {
                for sample in coalesced {
                    emit(action: .move, point: sample.location(in: self),
                         pointerType: activePointerType, buttons: btns)
                }
            } else {
                emit(action: .move, point: activeTouch.location(in: self),
                     pointerType: activePointerType, buttons: btns)
            }
            showMarker(at: activeTouch.location(in: self))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            let point = activeTouch.location(in: self)
            showMarker(at: point)
            emit(action: .up, point: point,
                 pointerType: activePointerType, buttons: 0)
            self.activeTouch = nil
            hideMarker()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            // iPadOS stole the touch (system gesture / window drag).
            // The red marker + cancel count in the overlay make this
            // visible during verification instead of a silent no-op.
            let point = activeTouch.location(in: self)
            showMarker(at: point, cancelled: true)
            emit(action: .cancel, point: point,
                 pointerType: activePointerType, buttons: 0)
            self.activeTouch = nil
            hideMarker()
        }

        @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
            // Hover is mouse-only; don't fight an active press/drag.
            guard activeTouch == nil else { return }
            switch recognizer.state {
            case .began, .changed:
                let point = recognizer.location(in: self)
                showMarker(at: point, faint: true)
                emit(action: .hover, point: point,
                     pointerType: 1, buttons: buttons(from: recognizer.buttonMask))
            case .ended, .cancelled, .failed:
                hideMarker()
            default:
                break
            }
        }
    }
}
