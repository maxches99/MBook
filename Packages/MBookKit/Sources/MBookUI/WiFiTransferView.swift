#if canImport(UIKit)
import CoreImage
import CoreImage.CIFilterBuiltins
import MBookLibrary
import MBookTransfer
import Observation
import SwiftUI
import UIKit

/// Передача по Wi-Fi (ADR-057): сервер живёт, пока открыт экран и приложение
/// на переднем плане; экран в это время не гаснет.
@MainActor
@Observable
final class WiFiTransferController {
    struct Received: Identifiable {
        let id: UUID
        var name: String
        var status: Status
    }

    enum Status: Equatable {
        case receiving(Double?)
        case imported(String)
        case duplicate(String)
        case failed(String)
    }

    private(set) var state = WiFiTransferServer.State.stopped
    private(set) var pin = ""
    private(set) var linkToken = ""
    private(set) var ipAddress: String?
    private(set) var hostName: String?
    private(set) var received: [Received] = []
    /// Сколько книг легло на полку за этот сеанс — полке пора обновиться.
    private(set) var importedCount = 0

    private let store: LibraryStore
    private var server: WiFiTransferServer?

    init(store: LibraryStore) {
        self.store = store
    }

    var isOn: Bool { server != nil }

    var port: UInt16? {
        if case .running(let port) = state { return port }
        return nil
    }

    /// Адрес по имени устройства: http://Maxs-iPhone.local:8421
    var hostURL: String? {
        guard let port, let hostName else { return nil }
        return "http://\(hostName):\(port)"
    }

    var ipURL: String? {
        guard let port, let ipAddress else { return nil }
        return "http://\(ipAddress):\(port)"
    }

    /// Ссылка для QR-кода: сразу с ключом, без ввода кода.
    var qrURL: String? {
        guard let ipURL else { return nil }
        return "\(ipURL)/?t=\(linkToken)"
    }

    func start() {
        guard server == nil else { return }
        let server = WiFiTransferServer(library: .store(store)) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        self.server = server
        pin = server.pin
        linkToken = server.linkToken
        ipAddress = LocalAddress.ipv4()
        hostName = LocalAddress.bonjourHostName()
        UIApplication.shared.isIdleTimerDisabled = true
        server.start { [weak self] state in
            Task { @MainActor in
                guard let self, self.server === server else { return }
                self.state = state
                // Сеть могла смениться, пока сервер поднимался.
                if case .running = state { self.ipAddress = LocalAddress.ipv4() }
            }
        }
    }

    func stop() {
        server?.stop()
        server = nil
        state = .stopped
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func handle(_ event: TransferEvent) {
        switch event {
        case .uploadStarted(let id, let name, _):
            received.insert(Received(id: id, name: name, status: .receiving(nil)), at: 0)
        case .uploadProgress(let id, let done, let total):
            update(id) { $0.status = .receiving(total > 0 ? Double(done) / Double(total) : nil) }
        case .uploadFinished(let id, _, let result):
            update(id) { item in
                switch result {
                case .imported(let title): item.status = .imported(title)
                case .duplicate(let title): item.status = .duplicate(title)
                case .failed(let message): item.status = .failed(message)
                }
            }
            if case .imported = result { importedCount += 1 }
        case .uploadRejected(let id, let name, let reason):
            let message = switch reason {
            case "too-large": String(localized: "файл слишком большой")
            case "not-a-book": String(localized: "это не книга")
            default: String(localized: "передача прервалась")
            }
            if let id, received.contains(where: { $0.id == id }) {
                update(id) { $0.status = .failed(message) }
            } else {
                received.insert(Received(id: id ?? UUID(), name: name, status: .failed(message)), at: 0)
            }
        case .pinChanged(let pin):
            self.pin = pin
        }
    }

    private func update(_ id: UUID, _ change: (inout Received) -> Void) {
        guard let index = received.firstIndex(where: { $0.id == id }) else { return }
        change(&received[index])
    }
}

struct WiFiTransferView: View {
    @State private var controller: WiFiTransferController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// Книга легла на полку — обновить полку.
    let onImported: () -> Void

    init(store: LibraryStore, onImported: @escaping () -> Void) {
        _controller = State(wrappedValue: WiFiTransferController(store: store))
        self.onImported = onImported
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Передача по Wi-Fi", isOn: Binding(
                        get: { controller.isOn },
                        set: { $0 ? controller.start() : controller.stop() }
                    ))
                } footer: {
                    Text("Откройте адрес в браузере компьютера в той же сети Wi-Fi и перетащите книги на страницу. Передача работает, пока открыт этот экран.")
                }
                if controller.isOn { addressSection }
                if !controller.received.isEmpty {
                    Section("Принято") {
                        ForEach(controller.received) { item in row(item) }
                    }
                }
            }
            .navigationTitle("Передача по Wi-Fi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        // Ушли с экрана или из приложения — сервер выключается.
        .onDisappear { controller.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { controller.stop() }
        }
        .onChange(of: controller.importedCount) { onImported() }
    }

    @ViewBuilder
    private var addressSection: some View {
        switch controller.state {
        case .running:
            if controller.ipURL == nil {
                Section {
                    Label("Нет подключения к Wi-Fi. Подключите телефон к той же сети, что и компьютер.", systemImage: "wifi.exclamationmark")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    if let hostURL = controller.hostURL {
                        LabeledContent("Адрес") { Text(hostURL).textSelection(.enabled).font(.body.monospaced()) }
                    }
                    if let ipURL = controller.ipURL {
                        LabeledContent(controller.hostURL == nil ? "Адрес" : "Или по IP") {
                            Text(ipURL).textSelection(.enabled).font(.body.monospaced())
                        }
                    }
                    LabeledContent("Код доступа") {
                        Text(controller.pin.enumerated().map { "\($1)\($0 == 2 ? " " : "")" }.joined())
                            .font(.title2.monospacedDigit().weight(.semibold))
                            .accessibilityLabel(controller.pin.map(String.init).joined(separator: " "))
                    }
                } header: {
                    Text("Откройте в браузере")
                } footer: {
                    Text("Страница попросит код с этого экрана. Код меняется при каждом включении.")
                }
                if let qr = controller.qrURL, let image = QRCode.image(for: qr) {
                    Section {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 220)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .accessibilityLabel("QR-код адреса")
                    } footer: {
                        Text("Наведите камеру другого телефона или планшета — страница откроется без кода.")
                    }
                }
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        case .starting, .stopped:
            Section { ProgressView().frame(maxWidth: .infinity) }
        }
    }

    private func row(_ item: WiFiTransferController.Received) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.name).lineLimit(1).truncationMode(.middle)
            switch item.status {
            case .receiving(let fraction):
                if let fraction { ProgressView(value: fraction) } else { ProgressView() }
            case .imported(let title):
                Label(String(localized: "На полке: «\(title)»"), systemImage: "checkmark.circle.fill")
                    .font(.footnote).foregroundStyle(.green)
            case .duplicate(let title):
                Label(String(localized: "Уже была на полке: «\(title)»"), systemImage: "equal.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            case .failed(let message):
                Label(String(localized: "Не удалось: \(message)"), systemImage: "xmark.octagon")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
    }
}

/// QR-код адреса — CoreImage, без библиотек.
enum QRCode {
    static func image(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
#endif
