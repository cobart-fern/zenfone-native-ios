import SwiftUI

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

                MetalVideoView(frameStore: session.frameStore)
                    .ignoresSafeArea()

                TouchCaptureView(videoRect: videoRect) { event in
                    session.sendTouch(event)
                }
                .ignoresSafeArea()

                VStack {
                    HStack(alignment: .top, spacing: 12) {
                        if panelVisible {
                            connectionPanel
                        }
                        Spacer()
                        statsPanel
                    }
                    Spacer()
                    bottomBar
                }
                .padding(16)
            }
        }
    }

    // MARK: - Connection panel

    private var connectionPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Zenfone Native")
                .font(.system(size: Token.titleSize, weight: .semibold))
                .foregroundColor(Token.panelText)

            VStack(alignment: .leading, spacing: 4) {
                Text("Zenfone IP（空欄で自動検出）")
                    .font(.system(size: Token.labelSize))
                    .foregroundColor(Token.panelMuted)
                TextField("192.168.43.1", text: $ipText)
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
                TextField("123456", text: $codeText)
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
        }
        .padding(16)
        .frame(width: 320)
        .background(Token.panelBackground)
        .cornerRadius(Token.cornerRadius)
    }

    // MARK: - Statistics overlay

    private var statsPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            statRow(label: "状態", value: session.state.rawValue)
            statRow(label: "相手", value: session.serverIP.isEmpty ? "-" : session.serverIP)
            statRow(label: "映像", value: "\(session.videoWidth)x\(session.videoHeight)")
            statRow(label: "受信fps", value: String(format: "%.0f", session.recvFPS))
            statRow(label: "kbps", value: String(format: "%.0f", session.recvKbps))
            statRow(label: "RTT ms", value: String(format: "%.1f", session.rttMs))
            statRow(label: "デコード ms", value: String(format: "%.2f", session.decodeMs))
            statRow(label: "破棄フレーム", value: "\(session.droppedFrames)")
        }
        .padding(12)
        .frame(width: 224)
        .background(Token.panelBackground)
        .cornerRadius(Token.cornerRadius)
    }

    private func statRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: Token.labelSize))
                .foregroundColor(Token.panelMuted)
            Spacer()
            Text(value)
                .font(.system(size: Token.valueSize).monospacedDigit())
                .foregroundColor(Token.panelText)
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
