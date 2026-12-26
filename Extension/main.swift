import NetworkExtension
import Dispatch

// A Network Extension system extension has an explicit process entry point.
// The provider class itself is named in Extension/Info.plist.
NEProvider.startSystemExtensionMode()
dispatchMain()
