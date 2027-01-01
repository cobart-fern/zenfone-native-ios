import SwiftUI
import UIKit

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

        override init(frame: CGRect) {
            super.init(frame: frame)
            addHoverRecognizer()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            addHoverRecognizer()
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
            emit(action: .down, point: touch.location(in: self),
                 pointerType: activePointerType, buttons: btns)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            let btns: UInt8 = activePointerType == 1
                ? max(buttons(from: event?.buttonMask ?? []), 0x01) : 0x01
            emit(action: .move, point: activeTouch.location(in: self),
                 pointerType: activePointerType, buttons: btns)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            emit(action: .up, point: activeTouch.location(in: self),
                 pointerType: activePointerType, buttons: 0)
            self.activeTouch = nil
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            emit(action: .cancel, point: activeTouch.location(in: self),
                 pointerType: activePointerType, buttons: 0)
            self.activeTouch = nil
        }

        @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
            // Hover is mouse-only; don't fight an active press/drag.
            guard activeTouch == nil else { return }
            switch recognizer.state {
            case .began, .changed:
                emit(action: .hover, point: recognizer.location(in: self),
                     pointerType: 1, buttons: buttons(from: recognizer.buttonMask))
            default:
                break
            }
        }
    }
}
