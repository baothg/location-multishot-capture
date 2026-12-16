import Flutter
import UIKit

/// Mirrors `LocationMultishotCapturePlugin` on Android: owns the method
/// channel, guards `pendingCameraResult`, and presents the native camera UI.
public class LocationMultishotCapturePlugin: NSObject, FlutterPlugin {
    private static let channelName =
        "location_multishot_capture/native_camera"

    private var pendingCameraResult: FlutterResult?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger(),
        )
        let instance = LocationMultishotCapturePlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public func handle(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult,
    ) {
        switch call.method {
        case "openCamera":
            openNativeCamera(call, result: result)
        case "clearSessionImages":
            ImageFileRepository().clearAllSessionImages()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func openNativeCamera(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult,
    ) {
        if pendingCameraResult != nil {
            result(FlutterError(
                code: "CAMERA_ALREADY_OPEN",
                message: "Native camera is already open.",
                details: nil,
            ))
            return
        }
        let config = NativeCameraConfig(arguments: call.arguments)
        if config.isInvalid {
            result([
                "status": "error",
                "errorCode": "INVALID_CAMERA_CONFIG",
                "errorMessage": "Cấu hình camera không hợp lệ.",
            ])
            return
        }
        guard let presenter = Self.topViewController() else {
            result(FlutterError(
                code: "NO_ACTIVITY",
                message: "Plugin is not attached to an activity yet.",
                details: nil,
            ))
            return
        }

        pendingCameraResult = result
        let viewController = NativeCameraViewController(config: config) {
            [weak self] payload in
            self?.pendingCameraResult?(payload)
            self?.pendingCameraResult = nil
        }
        presenter.present(viewController, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        var root: UIViewController?
        if #available(iOS 13.0, *) {
            root = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }?
                .rootViewController
        } else {
            root = UIApplication.shared.keyWindow?.rootViewController
        }
        var top = root
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
