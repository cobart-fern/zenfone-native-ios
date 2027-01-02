// swift-tools-version: 5.9
//
// Swift Playgrounds app package. The sources under Sources/ZenfoneNative
// are the single source of truth: the XcodeGen project (../project.yml)
// references the same directory, so both build paths compile identical code.
import PackageDescription
import AppleProductTypes

let package = Package(
    name: "ZenfoneNative",
    platforms: [
        .iOS("16.0")
    ],
    products: [
        .iOSApplication(
            name: "ZenfoneNative",
            targets: ["ZenfoneNative"],
            bundleIdentifier: "com.emu.zenfonenative",
            // teamIdentifier omitted (nil): Swift Playgrounds fills in
            // the signed-in team; an empty string is not a valid team.
            displayVersion: "1.1",
            bundleVersion: "5",
            supportedDeviceFamilies: [
                .pad,
                .phone
            ],
            supportedInterfaceOrientations: [
                .landscapeRight,
                .landscapeLeft
            ],
            capabilities: [
                .localNetwork(purposeString: "Zenfoneの仮想ディスプレイ映像をWi-Fi経由で受信し、タッチ入力を送信するために使用します。")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "ZenfoneNative",
            path: "Sources/ZenfoneNative"
        )
    ]
)
