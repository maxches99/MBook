import Foundation
#if os(iOS)
import ARKit
import AVFoundation
#endif

/// Есть ли на устройстве слежение за лицом (камера TrueDepth). На Mac и на iPhone/iPad
/// без Face ID — нет (ADR-103).
public enum GazeSupport {
    public static var isAvailable: Bool {
        #if os(iOS) && !targetEnvironment(simulator)
        ARFaceTrackingConfiguration.isSupported
        #else
        false
        #endif
    }

    public enum CameraAccess: Sendable { case granted, denied, undetermined }

    public static var cameraAccess: CameraAccess {
        #if os(iOS)
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .granted
        case .notDetermined: .undetermined
        default: .denied
        }
        #else
        .denied
        #endif
    }

    /// Спросить разрешение на камеру заранее, при включении, а не посреди книги.
    public static func requestCamera() async -> Bool {
        #if os(iOS)
        await AVCaptureDevice.requestAccess(for: .video)
        #else
        false
        #endif
    }
}

#if os(iOS)
/// Сессия ARKit с отслеживанием лица: из каждого кадра берутся только числа — где
/// лицо и глаза, куда они смотрят, моргание. Кадр камеры (`capturedImage`) не читается,
/// не хранится и никуда не уходит; глубина — только расстояние до лица.
/// Кадры обрабатываются на своей очереди, наружу — не чаще 30 раз в секунду.
final class GazeTracker: NSObject, ARSessionDelegate, @unchecked Sendable {
    private let session = ARSession()
    private let queue = DispatchQueue(label: "com.maxchesnikov.mbook.gaze", qos: .userInitiated)
    private let onSample: @Sendable (GazeRawSample) -> Void
    private let onFailure: @Sendable () -> Void
    /// Только на `queue`.
    private var lastEmit: TimeInterval = 0
    static let interval = 1.0 / 30

    init(onSample: @escaping @Sendable (GazeRawSample) -> Void, onFailure: @escaping @Sendable () -> Void = {}) {
        self.onSample = onSample
        self.onFailure = onFailure
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    func start() {
        guard ARFaceTrackingConfiguration.isSupported else { return }
        let configuration = ARFaceTrackingConfiguration()
        configuration.isLightEstimationEnabled = false
        configuration.maximumNumberOfTrackedFaces = 1
        // Самый редкий кадр из поддерживаемых: 30 в секунду читалке хватает с запасом,
        // а камера и нейросеть лица на 60 кадрах греют телефон вдвое сильнее.
        if let format = ARFaceTrackingConfiguration.supportedVideoFormats.min(by: { $0.framesPerSecond < $1.framesPerSecond }) {
            configuration.videoFormat = format
        }
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        session.pause()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let time = frame.timestamp
        guard time - lastEmit >= Self.interval else { return }
        lastEmit = time
        let face = frame.anchors.lazy.compactMap { $0 as? ARFaceAnchor }.first
        // Система камеры, повёрнутая к устройству в портрете: x — вправо, y — вверх,
        // плоскость экрана — z = 0. Ориентация интерфейса учитывается потом, в долях экрана.
        let view = frame.camera.viewMatrix(for: .portrait)
        onSample(Self.sample(face: face, view: view, time: time))
    }

    func session(_ session: ARSession, didFailWithError error: any Error) {
        onFailure()
    }

    func sessionWasInterrupted(_ session: ARSession) {
        onSample(GazeRawSample(time: ProcessInfo.processInfo.systemUptime, faceVisible: false, plane: nil, distance: nil))
    }

    static func sample(face: ARFaceAnchor?, view: simd_float4x4, time: TimeInterval) -> GazeRawSample {
        guard let face, face.isTracked else {
            return GazeRawSample(time: time, faceVisible: false, plane: nil, distance: nil)
        }
        let toView = view * face.transform
        let left = face.leftEyeTransform.columns.3
        let right = face.rightEyeTransform.columns.3
        let eyes = SIMD4<Float>((left.x + right.x) / 2, (left.y + right.y) / 2, (left.z + right.z) / 2, 1)
        let look = SIMD4<Float>(face.lookAtPoint, 1)
        let origin = toView * eyes
        let target = toView * look
        let o = SIMD3<Double>(Double(origin.x), Double(origin.y), Double(origin.z))
        let t = SIMD3<Double>(Double(target.x), Double(target.y), Double(target.z))
        let blink = max(face.blendShapes[.eyeBlinkLeft]?.doubleValue ?? 0, face.blendShapes[.eyeBlinkRight]?.doubleValue ?? 0)
        return GazeRawSample(
            time: time, faceVisible: true,
            plane: GazeGeometry.intersect(origin: o, target: t),
            distance: (o * o).sum().squareRoot(),
            blink: blink
        )
    }
}
#endif
