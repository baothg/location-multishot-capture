import AVFoundation
import CoreLocation
import UIKit

/// Layer-hosting view so the preview is a plain CALayer like Android's
/// TextureView.
final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}

private final class PaddedLabel: UILabel {
    var insets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }
    override var intrinsicContentSize: CGSize {
        var size = super.intrinsicContentSize
        size.width += insets.left + insets.right
        size.height += insets.top + insets.bottom
        return size
    }
}

/// Port of `NativeCameraActivity`: fullscreen camera, multi-shot capture with
/// per-photo location validation, and the same result contract delivered via
/// `completion`.
final class NativeCameraViewController: UIViewController {
    private enum CaptureStatus {
        case pendingLocation
        case valid
    }

    private struct CaptureRecord {
        let id: String
        let file: URL
        let width: Int
        let height: Int
        let orientation: Int
        let timestamp: Int64
        var status: CaptureStatus
        var latitude: Double?
        var longitude: Double?
        var distanceToTargetMeters: Float?
        var locationTimestamp: Int64?
    }

    private let config: NativeCameraConfig
    private let completion: ([String: Any]) -> Void
    private let repository = ImageFileRepository()
    private let cameraController = CameraController()
    private var locationService: LocationValidationService?
    private lazy var permissionProbe = CLLocationManager()

    private let previewView = PreviewView()
    private let backButton = UIButton(type: .system)
    private let shutterContainer = UIView()
    // Mirrors Android's `contentContainer`: holds every control so the whole
    // UI can be counter-rotated to stay glued to the device bezel.
    private let contentContainer = UIView()
    private let shutterButton = UIButton(type: .system)
    private let shutterProgress = UIActivityIndicatorView(style: .medium)
    private let confirmContainer = UIView()
    private let confirmButton = UIButton(type: .system)
    private let countBadge = UILabel()
    private let captureProgress = UIActivityIndicatorView(style: .medium)
    private let toastLabel = PaddedLabel()

    private var captures: [CaptureRecord] = []
    private var inFlightCaptures = 0
    private var lastShutterTapMs: Int64 = 0
    private var captureWatchdog: DispatchWorkItem?
    private var toastWorkItem: DispatchWorkItem?
    private var locationFailureDialogShowing = false
    private var permissionDialogShowing = false
    private var resultDelivered = false
    private var waitingForCameraPermission = false
    private var waitingForLocationPermission = false
    private var appliedDelta: CGFloat?
    private var appliedSize: CGSize = .zero
    private var interfaceTransitioning = false
    private var orientationWorkItem: DispatchWorkItem?

    private let processingQueue = DispatchQueue(
        label: "location_multishot_capture.image_processing")
    private var shutterPortraitConstraints: [NSLayoutConstraint] = []
    private var shutterLandscapeConstraints: [NSLayoutConstraint] = []

    init(
        config: NativeCameraConfig,
        completion: @escaping ([String: Any]) -> Void,
    ) {
        self.config = config
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        if !resultDelivered {
            completion([
                "status": "error",
                "errorCode": "CAMERA_SESSION_LOST",
                "errorMessage":
                    "Camera session was interrupted. Please open the camera again.",
            ])
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        repository.prepareCaptureSession()
        if config.hasLocationTarget {
            locationService = LocationValidationService(
                targetLatitude: config.targetLatitude!,
                targetLongitude: config.targetLongitude!,
                targetRadiusMeters: config.targetRadiusMeters!,
                initialLatitude: config.initialLatitude!,
                initialLongitude: config.initialLongitude!,
            ) { [weak self] result in
                self?.onLocationValidationResult(result)
            }
        }
        buildUi()
        wireCameraCallbacks()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil,
        )
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(deviceOrientationDidChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil,
        )
        updateCaptureUi()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
        deviceOrientationDidChange()
        // UIDevice.orientation can still be .unknown right after
        // beginGeneratingDeviceOrientationNotifications().
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.deviceOrientationDidChange()
        }
        evaluatePermissions()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updatePreviewOrientation()
        updateContentOrientation()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .all
    }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        .all
    }

    // MARK: - Permissions (mirrors hasRequiredPermissions/requestPermissions)

    private func evaluatePermissions() {
        if resultDelivered { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            if !waitingForCameraPermission {
                waitingForCameraPermission = true
                AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.waitingForCameraPermission = false
                        self?.evaluatePermissions()
                    }
                }
            }
            return
        case .authorized:
            break
        default:
            showRequiredPermissionDialog()
            return
        }

        if config.hasLocationTarget {
            let status: CLAuthorizationStatus
            if #available(iOS 14.0, *) {
                status = permissionProbe.authorizationStatus
            } else {
                status = CLLocationManager.authorizationStatus()
            }
            switch status {
            case .notDetermined:
                if !waitingForLocationPermission {
                    waitingForLocationPermission = true
                    permissionProbe.delegate = self
                    permissionProbe.requestWhenInUseAuthorization()
                }
                return
            case .authorizedAlways, .authorizedWhenInUse:
                break
            default:
                showRequiredPermissionDialog()
                return
            }
        }

        cameraController.start()
        updatePreviewOrientation()
        locationService?.startPeriodicUpdates()
    }

    @objc private func deviceOrientationDidChange() {
        // When the interface is allowed to rotate, UIDevice fires before
        // viewWillTransition. Wait a beat so we don't rotate the container
        // the wrong way and then snap it back.
        orientationWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.interfaceTransitioning else { return }
            self.updateContentOrientation(animated: true)
            self.updatePreviewOrientation()
        }
        orientationWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: item)
    }

    @objc private func appWillResignActive() {
        cameraController.stop()
        locationService?.stopPeriodicUpdates()
    }

    @objc private func appDidBecomeActive() {
        evaluatePermissions()
    }

    // MARK: - UI

    private func buildUi() {
        contentContainer.frame = view.bounds
        contentContainer.insetsLayoutMarginsFromSafeArea = false
        view.addSubview(contentContainer)

        previewView.translatesAutoresizingMaskIntoConstraints = false
        previewView.previewLayer.videoGravity = .resizeAspect
        previewView.previewLayer.session = cameraController.session
        contentContainer.addSubview(previewView)
        NSLayoutConstraint.activate([
            previewView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            previewView.bottomAnchor.constraint(
                equalTo: contentContainer.bottomAnchor),
            previewView.leadingAnchor.constraint(
                equalTo: contentContainer.leadingAnchor),
            previewView.trailingAnchor.constraint(
                equalTo: contentContainer.trailingAnchor),
        ])

        configureCircleButton(
            backButton,
            systemName: "arrow.left",
            background: UIColor(white: 0, alpha: 0.4),
            iconTint: .white,
        )
        backButton.addTarget(
            self, action: #selector(onBackClicked), for: .touchUpInside)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(backButton)
        NSLayoutConstraint.activate([
            backButton.topAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.topAnchor,
                constant: 20),
            backButton.leadingAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.leadingAnchor,
                constant: 20),
            backButton.widthAnchor.constraint(equalToConstant: 48),
            backButton.heightAnchor.constraint(equalToConstant: 48),
        ])

        shutterContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(shutterContainer)
        NSLayoutConstraint.activate([
            shutterContainer.widthAnchor.constraint(equalToConstant: 76),
            shutterContainer.heightAnchor.constraint(equalToConstant: 76),
        ])
        shutterPortraitConstraints = [
            shutterContainer.centerXAnchor.constraint(
                equalTo: contentContainer.centerXAnchor),
            shutterContainer.bottomAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.bottomAnchor,
                constant: -20),
        ]
        shutterLandscapeConstraints = [
            shutterContainer.trailingAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.trailingAnchor,
                constant: -20),
            shutterContainer.centerYAnchor.constraint(
                equalTo: contentContainer.centerYAnchor),
        ]
        NSLayoutConstraint.activate(shutterPortraitConstraints)

        configureCircleButton(
            shutterButton,
            systemName: "camera.fill",
            background: .white,
            iconTint: .black,
        )
        shutterButton.addTarget(
            self, action: #selector(onShutterClicked), for: .touchUpInside)
        pinCentered(shutterButton, in: shutterContainer, size: 76)
        pinCentered(shutterProgress, in: shutterContainer, size: 38)
        shutterProgress.color = .white
        shutterProgress.hidesWhenStopped = true

        confirmContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(confirmContainer)
        NSLayoutConstraint.activate([
            confirmContainer.widthAnchor.constraint(equalToConstant: 76),
            confirmContainer.heightAnchor.constraint(equalToConstant: 76),
            confirmContainer.trailingAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.trailingAnchor,
                constant: -20),
            confirmContainer.bottomAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.bottomAnchor,
                constant: -20),
        ])

        configureCircleButton(
            confirmButton,
            systemName: "checkmark",
            background: UIColor(red: 33 / 255, green: 150 / 255, blue: 243 / 255, alpha: 1),
            iconTint: .white,
        )
        confirmButton.addTarget(
            self, action: #selector(onConfirmClicked), for: .touchUpInside)
        pinCentered(confirmButton, in: confirmContainer, size: 56)
        pinCentered(captureProgress, in: confirmContainer, size: 28)
        captureProgress.color = .white
        captureProgress.hidesWhenStopped = true

        countBadge.textColor = .white
        countBadge.font = .systemFont(ofSize: 12)
        countBadge.textAlignment = .center
        countBadge.backgroundColor = .red
        countBadge.layer.cornerRadius = 12
        countBadge.clipsToBounds = true
        countBadge.isHidden = true
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        confirmContainer.addSubview(countBadge)
        NSLayoutConstraint.activate([
            countBadge.topAnchor.constraint(
                equalTo: confirmContainer.topAnchor),
            countBadge.trailingAnchor.constraint(
                equalTo: confirmContainer.trailingAnchor),
            countBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            countBadge.heightAnchor.constraint(equalToConstant: 24),
        ])

        toastLabel.textColor = .white
        toastLabel.font = .systemFont(ofSize: 14)
        toastLabel.textAlignment = .center
        toastLabel.backgroundColor = UIColor(white: 0, alpha: 0.8)
        toastLabel.layer.cornerRadius = 8
        toastLabel.clipsToBounds = true
        toastLabel.alpha = 0
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(toastLabel)
        NSLayoutConstraint.activate([
            toastLabel.centerXAnchor.constraint(
                equalTo: contentContainer.centerXAnchor),
            toastLabel.bottomAnchor.constraint(
                equalTo: contentContainer.layoutMarginsGuide.bottomAnchor,
                constant: -140),
        ])
    }

    private func configureCircleButton(
        _ button: UIButton,
        systemName: String,
        background: UIColor,
        iconTint: UIColor,
    ) {
        button.setImage(
            UIImage(systemName: systemName), for: .normal)
        button.tintColor = iconTint
        button.backgroundColor = background
        button.layer.cornerRadius = 24
        button.clipsToBounds = true
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func pinCentered(
        _ child: UIView,
        in container: UIView,
        size: CGFloat,
    ) {
        child.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(child)
        NSLayoutConstraint.activate([
            child.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            child.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            child.widthAnchor.constraint(equalToConstant: size),
            child.heightAnchor.constraint(equalToConstant: size),
        ])
    }

    // Mirrors Android's `isLandscapeMode`: orientation is judged from the
    // content container, which swaps bounds when counter-rotated, not from
    // the raw window bounds.
    private var isLandscape: Bool {
        contentContainer.bounds.width > contentContainer.bounds.height
    }

    private func updateShutterPosition() {
        if isLandscape {
            NSLayoutConstraint.deactivate(shutterPortraitConstraints)
            NSLayoutConstraint.activate(shutterLandscapeConstraints)
        } else {
            NSLayoutConstraint.deactivate(shutterLandscapeConstraints)
            NSLayoutConstraint.activate(shutterPortraitConstraints)
        }
    }

    /// Mirrors Android's `applyOrientation`: counter-rotates the content
    /// container by the delta between the physical device orientation and
    /// the interface orientation, so controls stay glued to the bezel even
    /// when the host app rotation-locks the interface.
    private func updateContentOrientation(animated: Bool = false) {
        if interfaceTransitioning { return }
        let delta = rotationDeltaRadians()
        let size = view.bounds.size
        if appliedDelta == delta && appliedSize == size { return }
        let rotationChanged = appliedDelta != nil && appliedDelta != delta
        appliedDelta = delta
        appliedSize = size

        let apply = { [self] in
            let bounds = view.bounds
            if abs(abs(delta) - .pi / 2) < 0.01 {
                // Landscape: swap dimensions like Android swaps MATCH_PARENT
                // layout params on the rotated container.
                contentContainer.bounds = CGRect(
                    x: 0, y: 0, width: bounds.height, height: bounds.width)
            } else {
                contentContainer.bounds = bounds
            }
            contentContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
            contentContainer.transform = CGAffineTransform(rotationAngle: delta)
            contentContainer.directionalLayoutMargins = rotatedSafeAreaMargins(
                delta: delta)
            updateShutterPosition()
            contentContainer.layoutIfNeeded()
        }
        guard animated && rotationChanged && view.window != nil else {
            apply()
            return
        }

        // The preview's videoOrientation switches instantly, so cross-fade
        // a frozen frame of the old preview (rotating with the container)
        // into the live one instead of letting the picture snap by 90 deg.
        let ghost = previewView.snapshotView(afterScreenUpdates: false)
        if let ghost {
            ghost.frame = previewView.frame
            contentContainer.insertSubview(ghost, aboveSubview: previewView)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updatePreviewOrientation()
        CATransaction.commit()
        UIView.animate(
            withDuration: 0.3, delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
            animations: {
                apply()
                ghost?.alpha = 0
            },
            completion: { _ in ghost?.removeFromSuperview() })
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator,
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        // The system is rotating the interface; the container just follows
        // the window (delta 0), so skip device-driven updates meanwhile.
        orientationWorkItem?.cancel()
        interfaceTransitioning = true
        coordinator.animate(
            alongsideTransition: { [self] _ in
                updatePreviewOrientation()
                contentContainer.transform = .identity
                contentContainer.bounds = CGRect(origin: .zero, size: size)
                contentContainer.center = CGPoint(
                    x: size.width / 2, y: size.height / 2)
                contentContainer.layoutIfNeeded()
            },
            completion: { [self] _ in
                interfaceTransitioning = false
                appliedDelta = nil
                updateContentOrientation()
            })
    }

    /// Rotation in radians applied to the content container: interface angle
    /// minus device angle, like Android's `-90 * display.rotation`. The
    /// window is glued to the device, so a device turned clockwise makes the
    /// UI look clockwise-rotated; rotating the container the other way
    /// cancels it. Both angles are expressed clockwise-positive
    /// (UIInterfaceOrientation landscape names are inverted vs
    /// UIDeviceOrientation, which is undone in the two helpers below).
    private func rotationDeltaRadians() -> CGFloat {
        interfaceAngleRadians() - deviceAngleRadians()
    }

    /// Angle the device's top edge is rotated from interface-portrait,
    /// clockwise-positive in UIKit coordinates.
    private func deviceAngleRadians() -> CGFloat {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return -.pi / 2
        case .landscapeRight: return .pi / 2
        case .portraitUpsideDown: return .pi
        case .portrait: return 0
        default:
            // faceUp / faceDown / unknown — treat as the interface's angle so
            // the delta collapses to zero and nothing re-rotates.
            return interfaceAngleRadians()
        }
    }

    private func interfaceAngleRadians() -> CGFloat {
        switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: return .pi / 2
        case .landscapeRight: return -.pi / 2
        case .portraitUpsideDown: return .pi
        default: return 0
        }
    }

    /// Re-expresses the view's safe-area insets in container coordinates so
    /// notch/home-indicator padding follows the bezel after rotation.
    private func rotatedSafeAreaMargins(delta: CGFloat) -> NSDirectionalEdgeInsets {
        let inset = view.safeAreaInsets
        let quarter = abs(abs(delta) - .pi / 2) < 0.01
        if !quarter && abs(abs(delta) - .pi) < 0.01 {
            return NSDirectionalEdgeInsets(
                top: inset.bottom, leading: inset.right,
                bottom: inset.top, trailing: inset.left)
        }
        if quarter && delta > 0 {
            return NSDirectionalEdgeInsets(
                top: inset.right, leading: inset.top,
                bottom: inset.left, trailing: inset.bottom)
        }
        if quarter {
            return NSDirectionalEdgeInsets(
                top: inset.left, leading: inset.bottom,
                bottom: inset.right, trailing: inset.top)
        }
        return NSDirectionalEdgeInsets(
            top: inset.top, leading: inset.left,
            bottom: inset.bottom, trailing: inset.right)
    }

    private func updatePreviewOrientation() {
        let orientation = currentVideoOrientation()
        if let connection = previewView.previewLayer.connection,
            connection.isVideoOrientationSupported
        {
            connection.videoOrientation = orientation
        }
        cameraController.setVideoOrientation(orientation)
    }

    /// Mirrors Android's `deviceRotation()`: the physical device orientation,
    /// not the interface orientation — the UI may be rotation-locked by the
    /// host app while the user still holds the device sideways.
    /// UIDeviceOrientation landscape names are inverted vs
    /// AVCaptureVideoOrientation, like the standard Camera2 formula on
    /// Android.
    private func currentVideoOrientation() -> AVCaptureVideoOrientation {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        case .portraitUpsideDown: return .portraitUpsideDown
        case .portrait: return .portrait
        default:
            // faceUp / faceDown / unknown — keep the interface's orientation
            switch view.window?.windowScene?.interfaceOrientation {
            case .landscapeLeft: return .landscapeLeft
            case .landscapeRight: return .landscapeRight
            case .portraitUpsideDown: return .portraitUpsideDown
            default: return .portrait
            }
        }
    }

    private func wireCameraCallbacks() {
        cameraController.onPhotoCaptured = { [weak self] data in
            self?.onPhotoCaptured(data)
        }
        cameraController.onCaptureFailed = { [weak self] message in
            guard let self = self else { return }
            self.captureWatchdog?.cancel()
            self.captureWatchdog = nil
            self.inFlightCaptures = max(0, self.inFlightCaptures - 1)
            self.updateCaptureUi()
            if !self.resultDelivered {
                self.showToast(message)
            }
        }
        cameraController.onCameraError = { [weak self] code, message in
            self?.finishWithError(code: code, message: message)
        }
    }

    // MARK: - Capture flow

    @objc private func onBackClicked() {
        handleBackRequest()
    }

    @objc private func onShutterClicked() {
        if inFlightCaptures > 0 { return }
        let now = Int64(ProcessInfo.processInfo.systemUptime * 1000)
        if now - lastShutterTapMs < Self.shutterDebounceMs { return }
        lastShutterTapMs = now
        if captures.count + inFlightCaptures >= config.remainingImageCount {
            showInfoDialog(
                title: "Đã đạt giới hạn",
                message:
                    "Bạn chỉ có thể chụp tối đa \(config.remainingImageCount) ảnh.",
            )
            return
        }
        inFlightCaptures += 1
        updateCaptureUi()
        scheduleCaptureWatchdog()
        // Serial sessionQueue ordering guarantees this lands before capture.
        cameraController.setVideoOrientation(currentVideoOrientation())
        cameraController.capturePhoto()
    }

    @objc private func onConfirmClicked() {
        let pendingCount = captures.filter {
            $0.status == .pendingLocation
        }.count
        if pendingCount > 0 {
            showInfoDialog(
                title: "Đang kiểm tra vị trí",
                message: "Vui lòng đợi hoàn tất kiểm tra vị trí của ảnh.",
            )
            return
        }
        let validCaptures = captures.filter { record in
            record.status == .valid &&
                (!config.hasLocationTarget ||
                    (record.latitude != nil && record.longitude != nil &&
                        record.distanceToTargetMeters != nil)) &&
                FileManager.default.fileExists(atPath: record.file.path)
        }
        if validCaptures.isEmpty || validCaptures.count != captures.count {
            return
        }
        finishConfirmed(validCaptures)
    }

    private func handleBackRequest() {
        if locationFailureDialogShowing || permissionDialogShowing { return }
        if captures.isEmpty {
            finishCancelled()
            return
        }
        let alert = UIAlertController(
            title: "Không lưu ảnh đã chụp",
            message: "Đồng ý quay lại và chưa ghi nhận ảnh đã chụp",
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: "Chụp tiếp", style: .cancel))
        alert.addAction(
            UIAlertAction(title: "Quay lại", style: .destructive) {
                [weak self] _ in
                self?.finishCancelled()
            })
        present(alert, animated: true)
    }

    private func onPhotoCaptured(_ data: Data) {
        captureWatchdog?.cancel()
        captureWatchdog = nil
        let captureId = UUID().uuidString
        processingQueue.async { [self] in
            let normalized = JpegNormalizer.normalize(data)
            let file = try? repository.savePending(
                captureId: captureId, bytes: normalized.data)
            DispatchQueue.main.async {
                self.inFlightCaptures = max(0, self.inFlightCaptures - 1)
                guard let file = file else {
                    self.updateCaptureUi()
                    self.showToast("Không thể lưu ảnh.")
                    return
                }
                if self.resultDelivered {
                    self.repository.discard(file)
                    return
                }
                self.captures.append(CaptureRecord(
                    id: captureId,
                    file: file,
                    width: normalized.width,
                    height: normalized.height,
                    orientation: normalized.orientation,
                    timestamp: Int64(Date().timeIntervalSince1970 * 1000),
                    status: self.config.hasLocationTarget
                        ? .pendingLocation : .valid,
                ))
                self.updateCaptureUi()
                if self.config.hasLocationTarget {
                    self.locationService?.validateCapture(captureId)
                }
            }
        }
    }

    private func scheduleCaptureWatchdog() {
        captureWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.inFlightCaptures > 0 else { return }
            self.inFlightCaptures = 0
            self.updateCaptureUi()
            if !self.resultDelivered {
                self.showToast("Không thể chụp ảnh.")
            }
        }
        captureWatchdog = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Self.captureWatchdogTimeoutMs),
            execute: item,
        )
    }

    private func onLocationValidationResult(
        _ result: LocationValidationService.ValidationResult,
    ) {
        if resultDelivered || locationFailureDialogShowing { return }
        let indices = result.captureIds.compactMap { id in
            captures.firstIndex { $0.id == id }
        }
        if indices.isEmpty { return }

        if !result.isValid || result.location == nil {
            let errorCode = result.location == nil
                ? "LOCATION_UNAVAILABLE" : "LOCATION_VALIDATION_FAILED"
            let message: String
            if result.location == nil {
                message = result.errorMessage
                    ?? "Không lấy được thông tin vị trí của bạn. Hãy kiểm tra định vị và thử lại"
            } else if let distance = result.rawDistanceToTargetMeters
                ?? result.distanceToTargetMeters
            {
                message =
                    "Bạn đang ở ngoài phạm vi cho phép cách \(formatDistance(distance))."
            } else {
                message = "Không xác định được khoảng cách đến vị trí cho phép."
            }
            showLocationFailureDialog(message: message, errorCode: errorCode)
            return
        }

        for index in indices {
            captures[index].status = .valid
            captures[index].latitude = result.location?.coordinate.latitude
            captures[index].longitude = result.location?.coordinate.longitude
            captures[index].distanceToTargetMeters =
                result.distanceToTargetMeters
            captures[index].locationTimestamp = result.locationCapturedAtMillis
        }
        updateCaptureUi()
    }

    private func retryLocationValidation() {
        locationFailureDialogShowing = false
        if resultDelivered || locationService == nil { return }
        captures
            .filter { $0.status == .pendingLocation }
            .forEach { locationService?.validateCapture($0.id) }
        updateCaptureUi()
    }

    private func updateCaptureUi() {
        countBadge.text = "\(captures.count)"
        countBadge.isHidden = captures.isEmpty

        let isProcessing = inFlightCaptures > 0 ||
            captures.contains { $0.status == .pendingLocation }

        shutterButton.isEnabled = inFlightCaptures == 0
        shutterButton.alpha = shutterButton.isEnabled ? 1 : 0.45
        if inFlightCaptures > 0 {
            shutterProgress.startAnimating()
        } else {
            shutterProgress.stopAnimating()
        }

        let allValid = !captures.isEmpty && captures.allSatisfy { record in
            record.status == .valid &&
                (!config.hasLocationTarget ||
                    (record.latitude != nil && record.longitude != nil &&
                        record.distanceToTargetMeters != nil)) &&
                FileManager.default.fileExists(atPath: record.file.path)
        }
        confirmButton.isEnabled = !isProcessing && allValid
        confirmButton.alpha = confirmButton.isEnabled ? 1 : 0.45
        if isProcessing {
            captureProgress.startAnimating()
        } else {
            captureProgress.stopAnimating()
        }
    }

    // MARK: - Finish paths

    private func finishConfirmed(_ validCaptures: [CaptureRecord]) {
        captureWatchdog?.cancel()
        locationService?.cancelAll()
        var images: [[String: Any]] = []
        do {
            for capture in validCaptures {
                let confirmedFile = try repository.confirmCapture(
                    captureId: capture.id, pendingFile: capture.file)
                images.append([
                    "id": capture.id,
                    "filePath": confirmedFile.path,
                    "width": capture.width,
                    "height": capture.height,
                    "orientation": capture.orientation,
                    "timestamp": capture.timestamp,
                    "latitude": capture.latitude ?? NSNull(),
                    "longitude": capture.longitude ?? NSNull(),
                    "locationTimestamp": capture.locationTimestamp ?? NSNull(),
                    "distanceToTargetMeters":
                        capture.distanceToTargetMeters ?? NSNull(),
                ])
            }
        } catch {
            finishWithError(
                code: "CONFIRM_FAILED", message: "Không thể lưu ảnh đã chụp.")
            return
        }
        deliver(["status": "confirmed", "images": images])
    }

    private func finishCancelled() {
        captureWatchdog?.cancel()
        locationService?.cancelAll()
        repository.discardAll(captures.map(\.file))
        captures.removeAll()
        deliver(["status": "cancelled"])
    }

    private func finishWithError(code: String, message: String) {
        captureWatchdog?.cancel()
        locationService?.cancelAll()
        repository.discardAll(captures.map(\.file))
        captures.removeAll()
        deliver([
            "status": "error",
            "errorCode": code,
            "errorMessage": message,
        ])
    }

    private func deliver(_ payload: [String: Any]) {
        if resultDelivered { return }
        resultDelivered = true
        cameraController.stop()
        completion(payload)
        dismiss(animated: true)
    }

    // MARK: - Dialogs & toast

    private func showRequiredPermissionDialog() {
        if permissionDialogShowing || resultDelivered { return }
        permissionDialogShowing = true
        let message = config.hasLocationTarget
            ? "Ứng dụng cần quyền camera và vị trí để chụp ảnh."
            : "Ứng dụng cần quyền camera để chụp ảnh."
        let alert = UIAlertController(
            title: "Cần cấp quyền", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Đóng", style: .cancel) {
            [weak self] _ in
            self?.finishCancelled()
        })
        present(alert, animated: true)
    }

    private func showLocationFailureDialog(message: String, errorCode: String) {
        if locationFailureDialogShowing || resultDelivered { return }
        locationFailureDialogShowing = true
        let alert = UIAlertController(
            title: "Không thể xác thực vị trí",
            message: message,
            preferredStyle: .alert,
        )
        let retry = UIAlertAction(title: "Thử lại", style: .default) {
            [weak self] _ in
            self?.retryLocationValidation()
        }
        let close = UIAlertAction(title: "Đóng", style: .default) {
            [weak self] _ in
            self?.finishWithError(code: errorCode, message: message)
        }
        alert.addAction(retry)
        alert.addAction(close)
        // iOS can't colour a single alert button; preferredAction renders the
        // retry label in bold, matching Android's emphasis.
        alert.preferredAction = retry
        present(alert, animated: true)
    }

    private func showInfoDialog(title: String, message: String) {
        if resultDelivered { return }
        let alert = UIAlertController(
            title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Đóng", style: .cancel))
        present(alert, animated: true)
    }

    private func showToast(_ message: String) {
        toastWorkItem?.cancel()
        toastLabel.text = message
        UIView.animate(withDuration: 0.2) { self.toastLabel.alpha = 1 }
        let item = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.3) { self?.toastLabel.alpha = 0 }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    private func formatDistance(_ distanceMeters: Float) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "vi_VN")
        if distanceMeters < 1000 {
            formatter.numberStyle = .decimal
            formatter.maximumFractionDigits = 0
            let value = formatter.string(
                from: NSNumber(value: Int(distanceMeters.rounded())))
                ?? "\(Int(distanceMeters.rounded()))"
            return "\(value) m"
        }
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        let value = formatter.string(
            from: NSNumber(value: distanceMeters / 1000))
            ?? String(format: "%.1f", distanceMeters / 1000)
        return "\(value) km"
    }

    private static let shutterDebounceMs: Int64 = 700
    private static let captureWatchdogTimeoutMs = 10_000
}

extension NativeCameraViewController: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        waitingForLocationPermission = false
        evaluatePermissions()
    }

    // iOS 13 signature.
    func locationManager(
        _ manager: CLLocationManager,
        didChangeAuthorization status: CLAuthorizationStatus,
    ) {
        waitingForLocationPermission = false
        evaluatePermissions()
    }
}
