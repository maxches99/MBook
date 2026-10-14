import Foundation
import MBookTypeset
import Observation
#if os(iOS)
import UIKit
#endif

/// Взгляд в открытой книге (ADR-103): держит камеру, пока она нужна, и переводит кадры
/// трекера в действия читалки. Камера работает, только когда одновременно: функция и хоть
/// одна её возможность включены, книга открыта и её страница видна, приложение активно,
/// нет режима энергосбережения, заряд не низкий и телефон не перегрет.
@MainActor
@Observable
public final class GazeController {
    public enum Status: Equatable, Sendable {
        case off
        /// Включено, но точке взгляда не с чем работать: нужна калибровка.
        case needsCalibration
        case running
        case paused(GazePowerPolicy.Reason)
        case unavailable
        case denied
    }

    public private(set) var status: Status = .off
    /// Ступень кегля по расстоянию (0 — кегль из настроек).
    public private(set) var fontStep = 0

    /// Листнуть вперёд. Читалка сама решает, можно ли сейчас (выделение, автолистание).
    @ObservationIgnored public var turnPage: (() -> Void)?
    /// Подсветить строку экрана с таким номером.
    @ObservationIgnored public var flashLine: ((Int) -> Void)?
    /// Предложить разобрать строку экрана.
    @ObservationIgnored public var offerReread: ((Int) -> Void)?
    /// Строки текущего экрана в долях экрана.
    @ObservationIgnored public var pageProvider: (() -> GazePage?)?
    /// Место сменилось — убрать подсказки прошлой страницы.
    @ObservationIgnored public var pageMoved: (() -> Void)?
    /// Ориентация интерфейса сейчас.
    @ObservationIgnored public var orientationProvider: (() -> GazeOrientation)?

    @ObservationIgnored private let store: GazeSettingsStore
    @ObservationIgnored private var engine: GazeEngine
    @ObservationIgnored private var appliedSettings: GazeSettings
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var isCovered = false
    @ObservationIgnored private var isAppActive = true
    @ObservationIgnored private var power = GazePowerPolicy()
    @ObservationIgnored private var pageDirty = true
    @ObservationIgnored private var pageCheckedAt: TimeInterval = 0
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    #if os(iOS)
    @ObservationIgnored private var tracker: GazeTracker?
    #endif

    public init(store: GazeSettingsStore = .shared) {
        self.store = store
        appliedSettings = store.settings
        engine = GazeEngine(features: store.settings.features, calibration: store.settings.calibration)
    }

    // MARK: - Жизнь книги

    /// Книга открыта и видна.
    public func open() {
        guard !isOpen else { return }
        isOpen = true
        observeSettings()
        observeSystem()
        evaluate()
    }

    public func close() {
        isOpen = false
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        evaluate()
    }

    /// Страницу закрыли лист, меню или панели — камера не нужна.
    public func setCovered(_ covered: Bool) {
        guard covered != isCovered else { return }
        isCovered = covered
        evaluate()
    }

    /// Место сменилось: новая страница, новая глава или перевёрстка.
    public func pageChanged() {
        pageDirty = true
        pageMoved?()
        for event in engine.pageTurned() { handle(event) }
    }

    /// Настройки страницы с поправкой кегля на расстояние.
    public func adjusted(_ settings: ReaderSettings) -> ReaderSettings {
        guard fontStep != 0 else { return settings }
        var adjusted = settings
        adjusted.fontSize = FontDistanceScaler.fontSize(base: settings.fontSize, step: fontStep)
        return adjusted
    }

    // MARK: - Когда камера работает

    private func evaluate() {
        let settings = store.settings
        if settings != appliedSettings {
            let recalibrated = settings.calibration != appliedSettings.calibration
            appliedSettings = settings
            engine.features = settings.features
            engine.calibration = settings.calibration
            if recalibrated { engine = GazeEngine(features: settings.features, calibration: settings.calibration) }
            if !settings.constantSize || !settings.isEnabled { fontStep = 0 }
        }
        let next: Status
        if !settings.isEnabled || settings.features.isEmpty || !isOpen {
            next = .off
        } else if !GazeSupport.isAvailable {
            next = .unavailable
        } else if GazeSupport.cameraAccess == .denied {
            next = .denied
        } else if !settings.needsCamera {
            next = .needsCalibration
        } else if let reason = power.pauseReason {
            next = .paused(reason)
        } else if isCovered || !isAppActive {
            next = .off
        } else {
            next = .running
        }
        if next != status { status = next }
        setTracking(next == .running)
    }

    private func setTracking(_ on: Bool) {
        #if os(iOS)
        if on, tracker == nil {
            let tracker = GazeTracker(onSample: { [weak self] sample in
                Task { @MainActor in self?.receive(sample) }
            }, onFailure: { [weak self] in
                Task { @MainActor in self?.trackerFailed() }
            })
            self.tracker = tracker
            engine.reset(time: ProcessInfo.processInfo.systemUptime)
            pageDirty = true
            tracker.start()
        } else if !on, let tracker {
            tracker.stop()
            self.tracker = nil
        }
        #endif
    }

    private func trackerFailed() {
        #if os(iOS)
        tracker?.stop()
        tracker = nil
        #endif
        if status == .running { status = .off }
    }

    private func receive(_ sample: GazeRawSample) {
        guard status == .running else { return }
        if pageDirty || sample.time - pageCheckedAt > 1 {
            engine.setPage(pageProvider?(), time: sample.time)
            pageDirty = false
            pageCheckedAt = sample.time
        }
        engine.orientation = orientationProvider?() ?? .portrait
        for event in engine.process(sample) { handle(event) }
    }

    private func handle(_ event: GazeEvent) {
        switch event {
        case .turnPage: turnPage?()
        case .flashLine(let line): flashLine?(line)
        case .reread(let line): offerReread?(line)
        case .fontStep(let step): if fontStep != step { fontStep = step }
        }
    }

    // MARK: - Наблюдение

    private func observeSettings() {
        withObservationTracking {
            _ = store.settings
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isOpen else { return }
                self.evaluate()
                self.observeSettings()
            }
        }
    }

    private func observeSystem() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ action: @escaping @MainActor (GazeController) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self)
                    self.evaluate()
                }
            })
        }
        on(.NSProcessInfoPowerStateDidChange) { $0.refreshPower() }
        on(ProcessInfo.thermalStateDidChangeNotification) { $0.refreshPower() }
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        on(UIDevice.batteryLevelDidChangeNotification) { $0.refreshPower() }
        on(UIDevice.batteryStateDidChangeNotification) { $0.refreshPower() }
        on(UIApplication.didBecomeActiveNotification) { $0.isAppActive = true }
        on(UIApplication.willResignActiveNotification) { $0.isAppActive = false }
        isAppActive = UIApplication.shared.applicationState == .active
        #endif
        refreshPower()
    }

    private func refreshPower() {
        var policy = GazePowerPolicy(
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState.rawValue
        )
        #if os(iOS)
        let device = UIDevice.current
        if device.batteryState != .unknown {
            policy.batteryLevel = Double(device.batteryLevel)
            policy.isCharging = device.batteryState == .charging || device.batteryState == .full
        }
        #endif
        power = policy
    }
}

#if os(iOS)
/// Экран для взгляда: калибровка и строки — в долях всего экрана в текущей ориентации,
/// а не окна (на iPad окно бывает частью экрана).
@MainActor
public enum GazeScreenSpace {
    /// Прямоугольник в координатах окна → доли экрана.
    public static func normalized(_ rect: CGRect, in window: UIWindow) -> CGRect {
        let screen = window.screen
        let converted = window.convert(rect, to: screen.coordinateSpace)
        let size = screen.bounds.size
        guard size.width > 0, size.height > 0 else { return .zero }
        return CGRect(x: converted.minX / size.width, y: converted.minY / size.height,
                      width: converted.width / size.width, height: converted.height / size.height)
    }

    /// Точка в долях экрана → координаты окна.
    public static func windowPoint(_ point: GazePoint, in window: UIWindow) -> CGPoint {
        let size = window.screen.bounds.size
        let screenPoint = CGPoint(x: point.x * size.width, y: point.y * size.height)
        return window.convert(screenPoint, from: window.screen.coordinateSpace)
    }

    public static func orientation(of scene: UIWindowScene?) -> GazeOrientation {
        switch (scene ?? activeScene)?.interfaceOrientation {
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        default: .portrait
        }
    }

    public static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    public static var keyWindow: UIWindow? {
        activeScene?.windows.first { $0.isKeyWindow } ?? activeScene?.windows.first
    }
}
#endif
