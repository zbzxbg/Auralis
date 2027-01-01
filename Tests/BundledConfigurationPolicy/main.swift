import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fatalError("FAIL: \(message)")
    }
}

require(
    BundledConfigurationPolicy.resourceName == "resolveconfiguration_9_1_88",
    "Spotify 9.2.x must always replay the 9.1.88 configuration"
)

print("BundledConfigurationPolicy tests passed")
