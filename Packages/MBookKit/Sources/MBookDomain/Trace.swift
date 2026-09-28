import Foundation
import os

/// Разметка для Instruments: интервалы попадают в дорожку Points of Interest
/// и в инструмент os_signpost. Когда Instruments не записывает, сигнпост
/// стоит единицы наносекунд, поэтому разметка остаётся и в релизе.
///
/// Имена интервалов — те же, что в бюджетах ARCHITECTURE §4.6: по ним
/// `scripts/profile.sh` собирает отчёт.
public enum Trace {
    public static let signposter = OSSignposter(subsystem: "com.maxchesnikov.mbook", category: .pointsOfInterest)

    /// Сколько памяти процесс занимает сейчас — то же число, что «Memory» в
    /// Xcode и лимит, по которому система выгружает приложение.
    public static func footprintMB() -> Int {
        footprintBytes() / 1_048_576
    }

    public static func footprintBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint)
    }

    /// Отметка памяти на таймлайне.
    public static func memory(_ label: StaticString) {
        signposter.emitEvent("Память", "\(label, privacy: .public): \(footprintMB()) МБ")
    }
}
