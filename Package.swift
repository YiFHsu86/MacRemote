// swift-tools-version: 6.0
// version: 0.6.0

import PackageDescription

let package = Package(
    name: "MacRemote",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .executable(name: "MacRemote", targets: ["MacRemote"]),
        .executable(name: "MacRemoteHost", targets: ["MacRemoteHost"]),
        .library(name: "RemoteKit", targets: ["RemoteKit"]),
    ],
    targets: [
        .target(name: "RemoteKit", path: "Sources/RemoteKit"),
        .target(name: "VirtualDisplayShim", path: "Sources/VirtualDisplayShim"),
        .target(name: "HostCore", dependencies: ["RemoteKit", "VirtualDisplayShim"], path: "Sources/HostCore"),
        .executableTarget(name: "MacRemoteHost", dependencies: ["RemoteKit", "HostCore"], path: "Sources/MacRemoteHost"),
        .executableTarget(name: "MacRemote", dependencies: ["RemoteKit"], path: "Sources/MacRemote"),
        .testTarget(name: "RemoteKitTests", dependencies: ["RemoteKit", "HostCore"], path: "Tests/RemoteKitTests"),
    ],
    swiftLanguageModes: [.v5]
)
