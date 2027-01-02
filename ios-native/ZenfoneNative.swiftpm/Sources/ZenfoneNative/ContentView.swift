import SwiftUI
import UIKit

/// Design tokens: spacing 4/8/12/16/24/32/48, four text sizes,
/// one accent colour, no decorative imagery.
private enum Token {
    static let accent = Color(red: 0.10, green: 0.55, blue: 0.95)
    static let panelBackground = Color.black.opacity(0.72)
    static let panelText = Color.white
    static let panelMuted = Color.white.opacity(0.65)
    static let titleSize: CGFloat = 20
    static let bodySize: CGFloat = 16
    static let labelSize: CGFloat = 13
    static let valueSize: CGFloat = 15
    static let cornerRadius: CGFloat = 12
}

struct ContentView: View {
    @StateObject private var session = SessionController()
    @AppStorage("zenfoneIP") private var ipText: String = ""
    @AppStorage("pairingCode") private var codeText: String = ""
    @State private var panelVisible = true
    @State private var statsVisible = true
    @State private var videoViewReady = false
    @State private var metalError: String = ""
    /// True when the app window is smaller than the screen (Split
    /// View / Slide Over / Stage Manager / Playgrounds window). In
    /// that state iPadOS owns the window chrome and top-edge drags,
    /// so touches there never reach this app no matter what it does;
    /// the UI says so instead of letting drag verification fail
    /// silently.
    @State private var isWindowed = false
    @State private var windowSizeText = ""

    private var codeIsValid: Bool {
        codeText.count == 6 && codeText.allSatisfy { $0.isNumber }
    }

    var body: some View {
        GeometryReader { geometry in
            // MetalVideoView/TouchCaptureView ignore the safe area, so
            // the video rect must be computed against the full-screen
            // size, not the safe-area size, or touch normalisation is
            // offset by the insets on devices that have them.
            let insets = geometry.safeAreaInsets
            let fullSize = CGSize(
                width: geometry.size.width + insets.leading + insets.trailing,
                height: geometry.size.height + insets.top + insets.bottom)
            let videoRect = aspectFitRect(
                container: fullSize,
                videoWidth: session.videoWidth,
                videoHeight: session.videoHeight)
            ZStack {
                Color.black.ignoresSafeArea()

                if videoViewReady {
                    MetalVideoView(frameStore: session.frameStore) { message in
                        metalError = message
                    }
                    .ignoresSafeArea()
                } else {
                    Text("起動中…")
                        .font(.system(size: Token.bodySize))
                        .foregroundColor(Token.panelMuted)
                }

                TouchCaptureView(videoRect: videoRect) { event in
                    session.sendTouch(event)
                }
                .ignoresSafeArea()

                // UIKit bridge: child view controller declaring
                // preferredScreenEdgesDeferringSystemGestures = all,
                // home-indicator auto-hide and hidden status bar, plus
                // windowed/fullscreen detection. Non-interactive.
                SystemGestureShield { windowed, sizeText in
                    if isWindowed != windowed { isWindowed = windowed }
                    if windowSizeText != sizeText { windowSizeText = sizeText }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)

                VStack {
                    HStack(alignment: .top, spacing: 12) {
                        if panelVisible {
                            connectionPanel
                        }
                        Spacer()
                        if statsVisible {
                            // Statistics must never steal a drag: the
                            // panel sits over the video's top-right,
                            // exactly where a window title-bar drag may
                            // start.
                            statsPanel
                                .allowsHitTesting(false)
                        }
                    }
                    Spacer()
                    if isWindowed, session.state == .connected {
                        windowedBanner
                    }
                    if !metalError.isEmpty {
                        errorBanner(metalError)
                    }
                    if !session.decoderError.isEmpty {
                        errorBanner(session.decoderError)
                    }
                    bottomBar
                }
                .padding(16)
            }
            // Defer every system edge gesture (home indicator,
            // Notification Center / Control Center, Slide Over): the
            // first edge swipe is delivered to the app, only a second
            // swipe triggers the system action. This is the SwiftUI
            // surface of preferredScreenEdgesDeferringSystemGestures.
            .defersSystemGestures(on: .all)
            .onAppear {
                // Let the UI render first; create the Metal view
                // shortly after so a Metal failure cannot take
                // down the whole launch.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    videoViewReady = true
                }
            }
            .onChange(of: session.state) { newState in
                // Connected: fold the connection panel away so the
                // whole video (including the top drag zone) receives
                // touches. Disconnected: bring it back for reconnect.
                if newState == .connected {
                    panelVisible = false
                } else if newState == .disconnected {
                    panelVisible = true
                }
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(.system(size: Token.labelSize))
            .foregroundColor(.red)
            .padding(8)
            .background(Token.panelBackground)
            .cornerRadius(8)
            .allowsHitTesting(false)
    }

    /// Shown while connected in a window: explains why top-edge drags
    /// cannot reach the app and what to do. Non-interactive so it
    /// never blocks the video area it floats over.
    private var windowedBanner: some View {
        HStack(spacing: 12) {
            Spacer()
            Text("ウィンドウ表示中（\(windowSizeText)）: 上端ドラッグはiPad側に取られます。"
                 + "ウィンドウ移動の検証は全画面（最大化）で行ってください")
                .font(.system(size: Token.labelSize))
                .foregroundColor(Token.panelText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Token.panelBackground)
                .cornerRadius(8)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    // MARK: - Connection panel

    private var connectionPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zenfone Native")
                .font(.system(size: Token.titleSize, weight: .semibold))
                .foregroundColor(Token.panelText)

            VStack(alignment: .leading, spacing: 4) {
                Text("Zenfone IP（Zenfone画面の検証パネルの数字。空欄で自動検出）")
                    .font(.system(size: Token.labelSize))
                    .foregroundColor(Token.panelMuted)
                TextField("例: 192.168.43.1", text: $ipText)
                    .keyboardType(.decimalPad)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .font(.system(size: Token.bodySize))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(Color.white)
                    .cornerRadius(8)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("6桁コード")
                    .font(.system(size: Token.labelSize))
                    .foregroundColor(Token.panelMuted)
                TextField("例: 123456", text: $codeText)
                    .keyboardType(.numberPad)
                    .autocorrectionDisabled(true)
                    .font(.system(size: Token.bodySize))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(Color.white)
                    .cornerRadius(8)
                    .onChange(of: codeText) { newValue in
                        let digits = newValue.filter { $0.isNumber }
                        if digits != newValue || digits.count > 6 {
                            codeText = String(digits.prefix(6))
                        }
                    }
            }

            if session.state == .disconnected {
                Button(action: {
                    session.connect(manualIP: ipText, code: codeText)
                }) {
                    Text("接続")
                        .font(.system(size: Token.bodySize, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(codeIsValid ? Token.accent : Color.gray)
                        .cornerRadius(8)
                }
                .disabled(!codeIsValid)
                if !codeIsValid {
                    Text("Zenfone側に表示される6桁コードを入力してください")
                        .font(.system(size: Token.labelSize))
                        .foregroundColor(Token.panelMuted)
                }
            } else {
                Button(action: {
                    session.disconnect()
                }) {
                    Text("切断")
                        .font(.system(size: Token.bodySize, weight: .semibold))
                        .foregroundColor(Token.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color.white.opacity(0.12))
                        .cornerRadius(8)
                }
            }

            if !session.statusMessage.isEmpty {
                Text(session.statusMessage)
                    .font(.system(size: Token.labelSize))
                    .foregroundColor(Token.panelMuted)
            }

            Divider()
                .background(Color.white.opacity(0.25))

            // iPadOS owns window chrome whenever this app is not
            // fullscreen (Split View / Slide Over / Stage Manager /
            // the Playgrounds run window): top-edge drags move the
            // iPad window and never reach the app, and no in-app API
            // can override that. Fullscreen is required for window
            // drag verification; edge swipes are deferred (first
            // swipe reaches the app, second triggers the system).
            Text("ウィンドウ移動の検証は全画面で: 分割表示・Slide Over・Stage Manager・"
                 + "Playgroundsのウィンドウ表示では、上端ドラッグをiPad側が奪います。"
                 + "ウィンドウを最大化するか、設定→ホーム画面とDock→マルチタスクで"
                 + "Stage Managerを切ってください。画面端スワイプは1回目がアプリに届き、"
                 + "2回目でシステム動作になります。")
                .font(.system(size: Token.labelSize))
                .foregroundColor(Token.panelMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 340)
        .background(Token.panelBackground)
        .cornerRadius(Token.cornerRadius)
    }

    // MARK: - Statistics overlay

    private var statsPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            statRow(label: "状態", value: session.state.rawValue)
            statRow(label: "相手", value: session.serverIP.isEmpty ? "-" : session.serverIP)
            statRow(label: "表示",
                    value: isWindowed ? "ウィンドウ \(windowSizeText)" : "全画面",
                    valueColor: isWindowed ? .orange : Token.panelText)
            statRow(label: "映像", value: "\(session.videoWidth)x\(session.videoHeight)")
            statRow(label: "受信fps", value: String(format: "%.0f", session.recvFPS))
            statRow(label: "kbps", value: String(format: "%.0f", session.recvKbps))
            statRow(label: "RTT ms", value: String(format: "%.1f", session.rttMs))
            statRow(label: "デコード ms", value: String(format: "%.2f", session.decodeMs))
            statRow(label: "受信バッファ",
                    value: session.recvBufferKB > 0 ? "\(session.recvBufferKB) KiB" : "-")
            statRow(label: "完了フレーム", value: "\(session.completedFrames)")
            statRow(label: "破棄（率）",
                    value: String(format: "%d (%.1f%%)",
                                  session.droppedFrames, session.dropRatePercent))
            statRow(label: "破棄内訳",
                    value: "組立\(session.droppedReassembler)/デコード\(session.droppedDecoder)")
            statRow(label: "キーフレーム要求", value: "\(session.keyframeRequests)回")
            statRow(label: "直近タッチ", value: session.touchLastAction)
            statRow(label: "タッチ座標", value: session.touchLastCoord)
            statRow(label: "タッチ d/m/u",
                    value: "\(session.touchDownCount)/\(session.touchMoveCount)/\(session.touchUpCount)")
            statRow(label: "タッチcancel",
                    value: "\(session.touchCancelCount)",
                    valueColor: session.touchCancelCount > 0 ? .red : Token.panelText)
        }
        .padding(12)
        .frame(width: 256)
        .background(Token.panelBackground)
        .cornerRadius(Token.cornerRadius)
    }

    private func statRow(label: String, value: String,
                         valueColor: Color = Token.panelText) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: Token.labelSize))
                .foregroundColor(Token.panelMuted)
            Spacer()
            Text(value)
                .font(.system(size: Token.valueSize).monospacedDigit())
                .foregroundColor(valueColor)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button(action: { panelVisible.toggle() }) {
                Text(panelVisible ? "パネルを隠す" : "パネルを表示")
                    .font(.system(size: Token.bodySize))
                    .foregroundColor(Token.panelText)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(Token.panelBackground)
                    .cornerRadius(8)
            }
            Button(action: { statsVisible.toggle() }) {
                Text(statsVisible ? "統計を隠す" : "統計を表示")
                    .font(.system(size: Token.bodySize))
                    .foregroundColor(Token.panelText)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(Token.panelBackground)
                    .cornerRadius(8)
            }
            if session.state == .connected {
                Button(action: { session.requestKeyframe() }) {
                    Text("キーフレーム要求")
                        .font(.system(size: Token.bodySize))
                        .foregroundColor(Token.panelText)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .background(Token.panelBackground)
                        .cornerRadius(8)
                }
            }
            Spacer()
        }
    }
}

// MARK: - System gesture shield (UIKit bridge)

/// Installs a child view controller that declares the classic UIKit
/// preferences (defer system gestures on all edges, auto-hide the
/// home indicator, hide the status bar) and reports whether the app
/// window is smaller than the screen.
///
/// SwiftUI's `.defersSystemGestures(on:)` / `.persistentSystemOverlays`
/// / `.statusBarHidden` are the primary mechanism; this child VC is a
/// second declaration for hosts that consult child view controllers.
/// Neither can override iPadOS window management when the app is not
/// fullscreen (Split View / Slide Over / Stage Manager / Playgrounds
/// window) — that case is surfaced in the UI instead.
private struct SystemGestureShield: UIViewRepresentable {
    var onWindowState: (Bool, String) -> Void

    func makeUIView(context: Context) -> ShieldView {
        let view = ShieldView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onWindowState = onWindowState
        return view
    }

    func updateUIView(_ uiView: ShieldView, context: Context) {
        uiView.onWindowState = onWindowState
        uiView.reportWindowState()
    }

    final class ShieldViewController: UIViewController {
        override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
        override var prefersHomeIndicatorAutoHidden: Bool { true }
        override var prefersStatusBarHidden: Bool { true }
        override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
            .landscape
        }
    }

    final class ShieldView: UIView {
        var onWindowState: ((Bool, String) -> Void)?
        private var child: ShieldViewController?
        private var lastReportedKey = ""

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // Attach after the current layout/update pass: mutating the
            // view-controller hierarchy mid-update can upset SwiftUI.
            DispatchQueue.main.async { [weak self] in
                self?.attachChildIfNeeded()
                self?.reportWindowState()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportWindowState()
        }

        private func attachChildIfNeeded() {
            guard child == nil, window != nil else { return }
            var responder: UIResponder? = self
            var host: UIViewController?
            while let current = responder {
                if let viewController = current as? UIViewController {
                    host = viewController
                    break
                }
                responder = current.next
            }
            guard let host else { return }
            let viewController = ShieldViewController()
            host.addChild(viewController)
            viewController.view.frame = .zero
            viewController.view.backgroundColor = .clear
            viewController.view.isUserInteractionEnabled = false
            host.view.addSubview(viewController.view)
            viewController.didMove(toParent: host)
            child = viewController
            host.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            host.setNeedsUpdateOfHomeIndicatorAutoHidden()
            host.setNeedsUpdateOfStatusBarAppearance()
        }

        func reportWindowState() {
            guard let window else { return }
            let screenBounds = window.windowScene?.screen.bounds ?? UIScreen.main.bounds
            let windowBounds = window.bounds
            let windowed = windowBounds.width < screenBounds.width - 1
                || windowBounds.height < screenBounds.height - 1
            let sizeText = "\(Int(windowBounds.width))x\(Int(windowBounds.height))"
            let key = "\(windowed)-\(sizeText)"
            guard key != lastReportedKey else { return }
            lastReportedKey = key
            let callback = onWindowState
            // Never mutate SwiftUI state synchronously from layout.
            DispatchQueue.main.async {
                callback?(windowed, sizeText)
            }
        }
    }
}
