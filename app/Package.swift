// swift-tools-version: 6.2
// The Splash desktop app: a window and a menu bar item around `splash serve`.

import PackageDescription

let package = Package(
    name: "Splash",
    platforms: [.macOS("26.4")],
    dependencies: [
        // Pinned: its tools sign the appcast the app checks.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
        // The drawer's terminal: a native view over a pseudo-terminal, MIT licensed, pinned as
        // Sparkle is.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.20.0"),
        // The voice chat's local speech models: Silero, Parakeet and Kokoro. Apache 2.0.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.8"),
        // Phonon, an optional voice for the voice chat. Code MIT or Apache 2.0.
        .package(url: "https://github.com/gradium-ai/xn-ptts.git", exact: "0.10.2"),
    ],
    targets: [
        .executableTarget(
            name: "Splash",
            dependencies: [.product(name: "Sparkle", package: "Sparkle"), .product(name: "SwiftTerm", package: "SwiftTerm"),
                           .product(name: "FluidAudio", package: "FluidAudio"),
                           .product(name: "ptts", package: "xn-ptts"), "llama"],
            path: "Sources/Splash",
            resources: [.copy("Transcript"), .copy("Faces"), .copy("Sounds"), .copy("Words")],
            // Sparkle.framework: in Contents/Frameworks of Splash.app, beside the executable in .build.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                           "-Xlinker", "-rpath", "-Xlinker", "@executable_path"])]
        ),
        // llama.cpp, MIT licensed, which runs the dictation's cleanup model inside the app.
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b13791/llama-b13791-xcframework.zip",
            checksum: "d84b62a546768d49d15a88a2a50ec5e3d899dbb27a8d7c88e6b8f06c43b39c3d"),
        .testTarget(name: "SplashTests", dependencies: ["Splash"], path: "Tests/SplashTests", resources: [.copy("Fakes")]),
    ]
)
