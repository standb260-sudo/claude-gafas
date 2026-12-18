// swift-tools-version: 5.9

// ClaudeGafas: habla con Claude a través de tus Ray-Ban Meta (Gen 2).
// Abre este archivo (o la carpeta renombrada a ClaudeGafas.swiftpm) con Xcode.

import PackageDescription
import AppleProductTypes

let package = Package(
    name: "ClaudeGafas",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .iOSApplication(
            name: "ClaudeGafas",
            targets: ["AppModule"],
            bundleIdentifier: "com.standb260.claudegafas",
            displayVersion: "1.0",
            bundleVersion: "1",
            accentColor: .presetColor(.orange),
            supportedDeviceFamilies: [
                .phone
            ],
            supportedInterfaceOrientations: [
                .portrait
            ],
            capabilities: [
                .microphone(purposeString: "ClaudeGafas usa el micrófono de tus gafas para escuchar tu pregunta."),
                .speechRecognition(purposeString: "ClaudeGafas convierte tu voz en texto para enviársela a Claude.")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: ".",
            exclude: ["README.md"]
        )
    ]
)
