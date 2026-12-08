// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LocalRAG",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "rag", targets: ["RAGCLI"]),
        .executable(name: "LocalRAG", targets: ["LocalRAGApp"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "HandyOCRHandoff", path: "Companion/Handoff"),
        .target(name: "LocalRAGCore", dependencies: ["CSQLite", "HandyOCRHandoff"]),
        .executableTarget(name: "RAGCLI", dependencies: ["LocalRAGCore"]),
        .executableTarget(name: "LocalRAGApp", dependencies: ["LocalRAGCore"]),
        .testTarget(name: "LocalRAGCoreTests", dependencies: ["LocalRAGCore", "HandyOCRHandoff"])
    ]
)
