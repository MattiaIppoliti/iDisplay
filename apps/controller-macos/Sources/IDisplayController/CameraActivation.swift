import AppKit
import SystemExtensions

final class CameraActivation: NSObject, OSSystemExtensionRequestDelegate {
    static let shared = CameraActivation()
    private static let identifier = "com.mattiaippoliti.idisplay.controller.camera"

    static var isBundled: Bool {
        Bundle.main.object(forInfoDictionaryKey: "IDisplayCameraAppGroup") != nil &&
            FileManager.default.fileExists(atPath: Bundle.main.bundleURL
                .appendingPathComponent("Contents/Library/SystemExtensions/\(identifier).systemextension").path)
    }

    @MainActor
    func install() {
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension extensionProperties: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        report("Allow iDisplay Camera in System Settings",
               detail: "After approving the camera extension, select iDisplay Camera in your video app.")
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        if result == .willCompleteAfterReboot {
            report("Restart to enable iDisplay Camera", detail: "macOS will finish activating the camera extension after restarting.")
        } else {
            report("iDisplay Camera is available",
                   detail: "Connect over Thunderbolt and select iDisplay Camera in your video app. macOS on the iMac may ask for camera access the first time.")
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        report("Could not activate iDisplay Camera", detail: error.localizedDescription)
    }

    private func report(_ title: String, detail: String) {
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = detail
            alert.runModal()
        }
    }
}
