import AVFoundation
import UIKit

/// iOS equivalent of `Camera2Controller`: owns the AVCaptureSession, the photo
/// output and the still-capture pipeline. All public calls hop onto
/// `sessionQueue`; callbacks are delivered on the main thread.
final class CameraController: NSObject {
    var onPhotoCaptured: ((Data) -> Void)?
    var onCaptureFailed: ((String) -> Void)?
    var onCameraError: ((String, String) -> Void)?

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(
        label: "location_multishot_capture.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private var configured = false
    private var isStopped = true
    private var pendingVideoOrientation: AVCaptureVideoOrientation = .portrait
    private var runtimeErrorObserver: NSObjectProtocol?

    deinit {
        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func start() {
        sessionQueue.async { [self] in
            isStopped = false
            if !configured {
                configureSession()
            }
            if configured && !session.isRunning {
                session.startRunning()
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            isStopped = true
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func setVideoOrientation(_ orientation: AVCaptureVideoOrientation) {
        sessionQueue.async { [self] in
            pendingVideoOrientation = orientation
            if let connection = photoOutput.connection(with: .video),
                connection.isVideoOrientationSupported
            {
                connection.videoOrientation = orientation
            }
        }
    }

    func capturePhoto() {
        sessionQueue.async { [self] in
            if isStopped || !configured || !session.isRunning {
                DispatchQueue.main.async {
                    self.onCaptureFailed?("Camera chưa sẵn sàng.")
                }
                return
            }
            let settings = AVCapturePhotoSettings(
                format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            if #available(iOS 16.0, *) {
                settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
            } else {
                settings.isHighResolutionPhotoEnabled = true
            }
            if let connection = photoOutput.connection(with: .video),
                connection.isVideoOrientationSupported
            {
                connection.videoOrientation = pendingVideoOrientation
            }
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        guard
            let device = AVCaptureDevice.default(
                .builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input),
            session.canAddOutput(photoOutput)
        else {
            DispatchQueue.main.async {
                self.onCameraError?(
                    "CAMERA_UNAVAILABLE", "Không thể truy cập camera.")
            }
            return
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        photoOutput.isHighResolutionCaptureEnabled = true
        configured = true

        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: session,
            queue: nil,
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.onCameraError?(
                    "CAMERA_UNAVAILABLE",
                    "Camera đang được ứng dụng khác sử dụng.",
                )
            }
        }
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?,
    ) {
        guard error == nil, let data = photo.fileDataRepresentation() else {
            DispatchQueue.main.async {
                self.onCaptureFailed?("Không thể chụp ảnh.")
            }
            return
        }
        DispatchQueue.main.async { self.onPhotoCaptured?(data) }
    }
}
