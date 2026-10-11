import CryptoKit
import Foundation
import zlib

/// ZIP резервной копии (ADR-095): пишется на диск по кускам, без сжатия (метод 0) и
/// сразу в ZIP64 — библиотека с аудиокнигами легко больше 4 ГБ, а одна аудиокнига —
/// больше 4 ГБ бывает тоже. Свой код, как у EPUB (ADR-006, ADR-009): `ZIPWriter`
/// собирает архив в памяти и знает только 32-битные поля, а здесь в памяти — только
/// центральный каталог. Книги и обложки уже сжаты, JSON заметок — малая доля копии.
final class BackupZipWriter {
    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var central = Data()
    private var count: UInt64 = 0
    private let time: UInt16
    private let date: UInt16
    static let chunk = 1 << 20

    init(url: URL, date now: Date = Date()) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        handle = try FileHandle(forWritingTo: url)
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        time = UInt16((parts.hour ?? 0) << 11 | (parts.minute ?? 0) << 5 | (parts.second ?? 0) / 2)
        date = UInt16(max(0, (parts.year ?? 1980) - 1980) << 9 | (parts.month ?? 1) << 5 | (parts.day ?? 1))
    }

    /// Файл с диска — кусками по мегабайту. Возвращает размер и SHA-256 записанного:
    /// файл мог измениться, пока его читали, — в копии и в манифесте ровно то, что легло.
    func add(file: URL, name: String, progress: (Int) -> Void = { _ in }) throws -> (size: UInt64, sha256: String) {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try add(name: name) { write in
            while true {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: Self.chunk), !chunk.isEmpty else { break }
                try write(chunk)
                progress(chunk.count)
            }
        }
    }

    func add(data: Data, name: String) throws -> (size: UInt64, sha256: String) {
        try add(name: name) { write in try write(data) }
    }

    private func add(name: String, body: ((Data) throws -> Void) throws -> Void) throws -> (size: UInt64, sha256: String) {
        let nameBytes = Data(name.utf8)
        let headerOffset = offset
        var header = Data()
        header.append(le32: 0x0403_4B50)
        header.append(le16: 45)
        header.append(le16: 0x0800)  // имена в UTF-8
        header.append(le16: 0)       // без сжатия
        header.append(le16: time)
        header.append(le16: date)
        header.append(le32: 0)       // CRC — после данных
        header.append(le32: 0xFFFF_FFFF)
        header.append(le32: 0xFFFF_FFFF)
        header.append(le16: UInt16(nameBytes.count))
        header.append(le16: 20)
        header.append(nameBytes)
        header.append(le16: 0x0001)  // ZIP64: размеры — тоже после данных
        header.append(le16: 16)
        header.append(le64: 0)
        header.append(le64: 0)
        try write(header)

        var crc = crc32(0, nil, 0)
        var sha = SHA256()
        var size: UInt64 = 0
        try body { chunk in
            chunk.withUnsafeBytes { buffer in
                guard let base = buffer.bindMemory(to: Bytef.self).baseAddress else { return }
                crc = crc32(crc, base, uInt(buffer.count))
            }
            sha.update(data: chunk)
            size += UInt64(chunk.count)
            try self.write(chunk)
        }

        // Заголовок дописывается на место: CRC и размеры из ZIP64-поля.
        let end = offset
        try handle.seek(toOffset: headerOffset + 14)
        var crcBytes = Data()
        crcBytes.append(le32: UInt32(crc))
        try handle.write(contentsOf: crcBytes)
        try handle.seek(toOffset: headerOffset + 30 + UInt64(nameBytes.count) + 4)
        var sizes = Data()
        sizes.append(le64: size)
        sizes.append(le64: size)
        try handle.write(contentsOf: sizes)
        try handle.seek(toOffset: end)

        central.append(le32: 0x0201_4B50)
        central.append(le16: 45)
        central.append(le16: 45)
        central.append(le16: 0x0800)
        central.append(le16: 0)
        central.append(le16: time)
        central.append(le16: date)
        central.append(le32: UInt32(crc))
        central.append(le32: 0xFFFF_FFFF)
        central.append(le32: 0xFFFF_FFFF)
        central.append(le16: UInt16(nameBytes.count))
        central.append(le16: 28)
        central.append(le16: 0)
        central.append(le16: 0)
        central.append(le16: 0)
        central.append(le32: 0)
        central.append(le32: 0xFFFF_FFFF)
        central.append(nameBytes)
        central.append(le16: 0x0001)
        central.append(le16: 24)
        central.append(le64: size)
        central.append(le64: size)
        central.append(le64: headerOffset)
        count += 1
        return (size, sha.finalize().map { String(format: "%02x", $0) }.joined())
    }

    func finish() throws {
        let start = offset
        try write(central)
        let zip64End = offset
        var tail = Data()
        tail.append(le32: 0x0606_4B50)
        tail.append(le64: 44)
        tail.append(le16: 45)
        tail.append(le16: 45)
        tail.append(le32: 0)
        tail.append(le32: 0)
        tail.append(le64: count)
        tail.append(le64: count)
        tail.append(le64: UInt64(central.count))
        tail.append(le64: start)
        tail.append(le32: 0x0706_4B50)
        tail.append(le32: 0)
        tail.append(le64: zip64End)
        tail.append(le32: 1)
        tail.append(le32: 0x0605_4B50)
        tail.append(le16: 0)
        tail.append(le16: 0)
        tail.append(le16: 0xFFFF)
        tail.append(le16: 0xFFFF)
        tail.append(le32: 0xFFFF_FFFF)
        tail.append(le32: 0xFFFF_FFFF)
        tail.append(le16: 0)
        try write(tail)
        try handle.synchronize()
        try handle.close()
    }

    func abandon() {
        try? handle.close()
    }

    private func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
    }
}

/// Чтение резервной копии: центральный каталог (с ZIP64) и содержимое — потоком
/// с диска, не целиком в память. Сжатые записи не принимаются: копию пишет только
/// MBook, и метод 0 — часть формата.
struct BackupZipReader {
    struct Entry: Sendable {
        let name: String
        let size: UInt64
        let method: UInt16
        let localOffset: UInt64
    }

    let url: URL
    let fileSize: UInt64
    private(set) var entries: [String: Entry] = [:]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { throw BackupError.notBackup }
        let tailLength = min(fileSize, 65_557 + 76)
        try handle.seek(toOffset: fileSize - tailLength)
        let tail = try handle.read(upToCount: Int(tailLength)) ?? Data()
        guard let eocd = Self.lastIndex(of: 0x0605_4B50, in: tail, from: tail.count - 22) else { throw BackupError.notBackup }
        var total = UInt64(tail.le16(eocd + 10))
        var cdSize = UInt64(tail.le32(eocd + 12))
        var cdOffset = UInt64(tail.le32(eocd + 16))
        if eocd >= 20, tail.le32(eocd - 20) == 0x0706_4B50 {
            let zip64Offset = tail.le64(eocd - 20 + 8)
            guard zip64Offset + 56 <= fileSize else { throw BackupError.damaged(String(localized: "обрезан конец архива")) }
            try handle.seek(toOffset: zip64Offset)
            let record = try handle.read(upToCount: 56) ?? Data()
            guard record.count == 56, record.le32(0) == 0x0606_4B50 else {
                throw BackupError.damaged(String(localized: "обрезан конец архива"))
            }
            total = record.le64(32)
            cdSize = record.le64(40)
            cdOffset = record.le64(48)
        }
        guard cdOffset + cdSize <= fileSize, cdSize < 512 << 20 else {
            throw BackupError.damaged(String(localized: "оглавление архива указывает за его конец"))
        }
        try handle.seek(toOffset: cdOffset)
        let directory = try handle.read(upToCount: Int(cdSize)) ?? Data()
        guard directory.count == Int(cdSize) else { throw BackupError.damaged(String(localized: "обрезано оглавление архива")) }

        var position = 0
        for _ in 0..<total {
            guard position + 46 <= directory.count, directory.le32(position) == 0x0201_4B50 else {
                throw BackupError.damaged(String(localized: "битое оглавление архива"))
            }
            let method = directory.le16(position + 10)
            var size = UInt64(directory.le32(position + 24))
            let nameLength = Int(directory.le16(position + 28))
            let extraLength = Int(directory.le16(position + 30))
            let commentLength = Int(directory.le16(position + 32))
            var local = UInt64(directory.le32(position + 42))
            let nameStart = position + 46
            guard nameStart + nameLength + extraLength <= directory.count else {
                throw BackupError.damaged(String(localized: "битое оглавление архива"))
            }
            let name = String(decoding: directory[nameStart..<nameStart + nameLength], as: UTF8.self)
            // ZIP64: поля, записанные как 0xFFFFFFFF, лежат в дополнительном поле по порядку.
            var extra = nameStart + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = directory.le16(extra)
                let length = Int(directory.le16(extra + 2))
                if id == 0x0001 {
                    var field = extra + 4
                    if size == 0xFFFF_FFFF, field + 8 <= extraEnd { size = directory.le64(field); field += 8 }
                    if directory.le32(position + 20) == 0xFFFF_FFFF, field + 8 <= extraEnd { field += 8 }
                    if local == 0xFFFF_FFFF, field + 8 <= extraEnd { local = directory.le64(field) }
                }
                extra += 4 + length
            }
            if !name.hasSuffix("/") {
                entries[name] = Entry(name: name, size: size, method: method, localOffset: local)
            }
            position = nameStart + nameLength + extraLength + commentLength
        }
    }

    /// Небольшая запись целиком: манифест, индекс библиотеки, заметки книги.
    func data(_ name: String, limit: UInt64 = 256 << 20) throws -> Data {
        guard let entry = entries[name] else { throw BackupError.damaged(String(localized: "нет файла \(name)")) }
        guard entry.size <= limit else { throw BackupError.damaged(String(localized: "слишком большой файл \(name)")) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: try dataOffset(of: entry, handle: handle))
        let data = try handle.read(upToCount: Int(entry.size)) ?? Data()
        guard data.count == Int(entry.size) else { throw BackupError.damaged(String(localized: "обрезан файл \(name)")) }
        return data
    }

    /// Запись — в файл, кусками, со сверкой SHA-256 с манифестом. Не сошлось —
    /// файл не остаётся, а ошибка называет запись.
    func extract(_ name: String, to target: URL, sha256 expected: String, progress: (Int) -> Void = { _ in }) throws {
        guard let entry = entries[name] else { throw BackupError.damaged(String(localized: "нет файла \(name)")) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: try dataOffset(of: entry, handle: handle))
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
        }
        let output = try FileHandle(forWritingTo: target)
        var sha = SHA256()
        var left = entry.size
        do {
            while left > 0 {
                try Task.checkCancellation()
                let want = Int(min(left, UInt64(BackupZipWriter.chunk)))
                guard let chunk = try handle.read(upToCount: want), chunk.count == want else {
                    throw BackupError.damaged(String(localized: "обрезан файл \(name)"))
                }
                sha.update(data: chunk)
                try output.write(contentsOf: chunk)
                left -= UInt64(want)
                progress(want)
            }
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        let digest = sha.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected else {
            try? FileManager.default.removeItem(at: target)
            throw BackupError.damaged(String(localized: "не сходится контрольная сумма \(name)"))
        }
    }

    private func dataOffset(of entry: Entry, handle: FileHandle) throws -> UInt64 {
        guard entry.method == 0 else { throw BackupError.damaged(String(localized: "сжатый файл \(entry.name)")) }
        guard entry.localOffset + 30 <= fileSize else { throw BackupError.damaged(String(localized: "обрезан файл \(entry.name)")) }
        try handle.seek(toOffset: entry.localOffset)
        let header = try handle.read(upToCount: 30) ?? Data()
        guard header.count == 30, header.le32(0) == 0x0403_4B50 else {
            throw BackupError.damaged(String(localized: "битый заголовок \(entry.name)"))
        }
        let start = entry.localOffset + 30 + UInt64(header.le16(26)) + UInt64(header.le16(28))
        guard start + entry.size <= fileSize else { throw BackupError.damaged(String(localized: "обрезан файл \(entry.name)")) }
        return start
    }

    private static func lastIndex(of signature: UInt32, in data: Data, from start: Int) -> Int? {
        var index = start
        while index >= 0 {
            if data.le32(index) == signature { return index }
            index -= 1
        }
        return nil
    }
}

extension Data {
    fileprivate mutating func append(le16 value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func append(le32 value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func append(le64 value: UInt64) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate func le16(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let base = startIndex + offset
        return UInt16(self[base]) | UInt16(self[base + 1]) << 8
    }

    fileprivate func le32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        return UInt32(le16(offset)) | UInt32(le16(offset + 2)) << 16
    }

    fileprivate func le64(_ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= count else { return 0 }
        return UInt64(le32(offset)) | UInt64(le32(offset + 4)) << 32
    }
}
