import MBookReader
import SwiftUI

/// «Читалка видит читателя» в настройках (ADR-103): главный выключатель (по умолчанию
/// выключен), возможности по отдельности, калибровка и честное объяснение, что делает камера.
/// На Mac и на устройствах без TrueDepth — неактивно, с пояснением.
public struct GazeSettingsSection: View {
    @Bindable private var store = GazeSettingsStore.shared
    @State private var showsCalibration = false
    @State private var cameraDenied = false

    public init() {}

    private var isAvailable: Bool { GazeSupport.isAvailable }

    public var body: some View {
        Section {
            Toggle("Читалка видит читателя", isOn: Binding(get: { store.settings.isEnabled && isAvailable }, set: { setEnabled($0) }))
                .disabled(!isAvailable)
            if isAvailable, store.settings.isEnabled {
                Toggle("Листать взглядом", isOn: $store.settings.autoTurn)
                Toggle("Подсвечивать строку после паузы", isOn: $store.settings.returnToLine)
                if store.settings.returnToLine {
                    Stepper(value: $store.settings.awaySeconds, in: 2...10, step: 1) {
                        LabeledContent("Если не смотрели на экран", value: String(localized: "\(Int(store.settings.awaySeconds)) с"))
                    }
                }
                Toggle("Подсказка при перечитывании", isOn: $store.settings.rereadHints)
                Toggle("Шрифт по расстоянию до лица", isOn: $store.settings.constantSize)
                Button(store.settings.calibration == nil ? String(localized: "Откалибровать взгляд") : String(localized: "Откалибровать заново")) {
                    showsCalibration = true
                }
                if let calibration = store.settings.calibration {
                    LabeledContent("Калибровка", value: calibration.date.formatted(date: .abbreviated, time: .omitted))
                } else if store.settings.features.needsGaze {
                    Text("Без калибровки работает только шрифт по расстоянию: чтобы листать взглядом и находить строку, читалке нужно знать, куда вы смотрите.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if cameraDenied {
                    Text("Нет доступа к камере. Разрешите его в Настройках → MBook.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Взгляд")
        } footer: {
            footer
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showsCalibration) {
            GazeCalibrationView { result in
                if let result { store.settings.calibration = result }
                showsCalibration = false
            }
        }
        #endif
        .onAppear { cameraDenied = isAvailable && store.settings.isEnabled && GazeSupport.cameraAccess == .denied }
    }

    @ViewBuilder
    private var footer: some View {
        #if os(macOS)
        Text("На Mac нет камеры TrueDepth: эта возможность есть только на iPhone и iPad с Face ID.")
        #else
        if isAvailable {
            Text("Пока открыта книга, камера TrueDepth следит, куда вы смотрите и как далеко лицо: дочитали страницу — она листается, отвлеклись — при возвращении мелькнёт строка, где остановились. Всё считается на устройстве: камера ничего не записывает, кадры не сохраняются и никуда не уходят. В фоне, в режиме энергосбережения и при заряде ниже 20 % камера выключена.")
        } else {
            Text("Нужна камера TrueDepth — она есть у iPhone и iPad с Face ID.")
        }
        #endif
    }

    private func setEnabled(_ on: Bool) {
        guard on else {
            store.settings.isEnabled = false
            cameraDenied = false
            return
        }
        Task { @MainActor in
            switch GazeSupport.cameraAccess {
            case .granted: break
            case .undetermined:
                guard await GazeSupport.requestCamera() else {
                    cameraDenied = true
                    return
                }
            case .denied:
                cameraDenied = true
                return
            }
            cameraDenied = false
            store.settings.isEnabled = true
            if store.settings.calibration == nil, store.settings.features.needsGaze { showsCalibration = true }
        }
    }
}

#if os(iOS)
/// Калибровка взгляда: точка обходит углы экрана и центр, глаза следят за ней. Потом —
/// проверка на глаз: точка взгляда поверх экрана. Около десяти секунд.
struct GazeCalibrationView: View {
    @State private var controller = GazeCalibrationController()
    let onDone: (GazeCalibration?) -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                switch controller.phase {
                case .intro: intro
                case .running: running(in: geometry)
                case .check: check(in: geometry)
                case .failed: failed
                }
            }
        }
        .ignoresSafeArea()
        .onAppear { controller.orientationProvider = { GazeScreenSpace.orientation(of: nil) } }
        .onDisappear { controller.stop() }
    }

    private var intro: some View {
        VStack(spacing: 18) {
            Image(systemName: "eye")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("Калибровка взгляда")
                .font(.title2.weight(.semibold))
            Text("Держите устройство так, как обычно читаете, и следите глазами за точкой: она побывает в углах экрана и в центре. Это около десяти секунд. Камера ничего не записывает.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Начать") { controller.start() }
                .buttonStyle(.borderedProminent)
            Button("Отмена") { onDone(nil) }
        }
        .padding(32)
        .frame(maxWidth: 520)
    }

    private func running(in geometry: GeometryProxy) -> some View {
        ZStack {
            if let target = controller.run.current {
                let progress = controller.run.progress(at: controller.now)
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 34 - 22 * progress, height: 34 - 22 * progress)
                    .overlay(Circle().fill(.background).frame(width: 4, height: 4))
                    .position(position(of: target, in: geometry))
                    .animation(.easeInOut(duration: 0.35), value: controller.run.index)
                    .accessibilityLabel("Точка калибровки")
            }
            if !controller.faceVisible {
                Text("Лицо не видно — держите устройство перед собой")
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .position(x: geometry.size.width / 2, y: geometry.size.height * 0.3)
            }
        }
    }

    private func check(in geometry: GeometryProxy) -> some View {
        ZStack {
            if let point = controller.point {
                Circle()
                    .stroke(Color.accentColor, lineWidth: 3)
                    .frame(width: 44, height: 44)
                    .position(position(of: point, in: geometry))
                    .accessibilityHidden(true)
            }
            VStack(spacing: 14) {
                Text("Посмотрите в разные места экрана: кружок должен идти за взглядом. Точность — несколько строк, не слово.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button("Ещё раз") { controller.start() }
                        .buttonStyle(.bordered)
                    Button("Сохранить") {
                        controller.stop()
                        onDone(controller.result)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(maxWidth: 480)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding()
        }
    }

    private var failed: some View {
        VStack(spacing: 18) {
            Image(systemName: "eye.trianglebadge.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Не получилось: взгляд не сошёлся с точками. Держите устройство неподвижно, на обычном для чтения расстоянии, и попробуйте ещё раз.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Ещё раз") { controller.start() }
                .buttonStyle(.borderedProminent)
            Button("Отмена") { onDone(nil) }
        }
        .padding(32)
        .frame(maxWidth: 520)
    }

    /// Доли экрана → точка в этом виде (на iPad окно может быть частью экрана).
    private func position(of point: GazePoint, in geometry: GeometryProxy) -> CGPoint {
        let frame = geometry.frame(in: .global)
        guard let window = GazeScreenSpace.keyWindow else {
            return CGPoint(x: point.x * frame.width, y: point.y * frame.height)
        }
        let inWindow = GazeScreenSpace.windowPoint(point, in: window)
        return CGPoint(x: inWindow.x - frame.minX, y: inWindow.y - frame.minY)
    }
}
#endif
