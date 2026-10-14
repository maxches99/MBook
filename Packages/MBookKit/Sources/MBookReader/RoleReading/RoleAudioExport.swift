import AVFoundation
import CoreMedia
import Foundation
import MBookSpeech
import Observation

/// Озвучка в файл: `AVSpeechSynthesizer.write` отдаёт буферы фразы, они приводятся
/// к одному формату (22 050 Гц, моно) и пишутся подряд в PCM-файл. Фраза за фразой:
/// следующая — только когда пришёл пустой буфер (конец предыдущей).
final class SpeechFileRenderer: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    static let sampleRate = 22_050.0
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    let file: AVAudioFile
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var converters: [String: AVAudioConverter] = [:]
    private var continuation: CheckedContinuation<Void, any Error>?
    private var failure: (any Error)?
    /// Сколько кадров записано — время для глав.
    private(set) var frames: AVAudioFramePosition = 0

    init(url: URL) throws {
        file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        super.init()
        synthesizer.delegate = self
        // Озвучка в файл не должна звучать и не трогает аудиосессию читалки.
        #if os(iOS)
        synthesizer.usesApplicationAudioSession = false
        #endif
    }

    var seconds: Double { Double(frames) / Self.sampleRate }

    func render(_ utterance: AVSpeechUtterance) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.withLock { self.continuation = continuation }
                synthesizer.write(utterance) { [weak self] buffer in
                    guard let self else { return }
                    guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                        self.finish(nil)
                        return
                    }
                    do { try self.append(pcm) } catch { self.finish(error) }
                }
            }
        } onCancel: {
            self.synthesizer.stopSpeaking(at: .immediate)
            self.finish(CancellationError())
        }
    }

    /// Тишина между репликами и главами.
    func silence(_ seconds: Double) throws {
        let count = AVAudioFrameCount(seconds * Self.sampleRate)
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return }
        buffer.frameLength = count
        if let data = buffer.floatChannelData { data[0].update(repeating: 0, count: Int(count)) }
        try file.write(from: buffer)
        frames += AVAudioFramePosition(count)
    }

    private func finish(_ error: (any Error)?) {
        let pending: CheckedContinuation<Void, any Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }

    private func append(_ buffer: AVAudioPCMBuffer) throws {
        let source = buffer.format
        if source.sampleRate == format.sampleRate, source.channelCount == 1, source.commonFormat == .pcmFormatFloat32,
           !source.isInterleaved {
            try file.write(from: buffer)
            frames += AVAudioFramePosition(buffer.frameLength)
            return
        }
        let key = "\(source.sampleRate)|\(source.channelCount)|\(source.commonFormat.rawValue)|\(source.isInterleaved)"
        let converter = lock.withLock { () -> AVAudioConverter? in
            if let existing = converters[key] { return existing }
            let made = AVAudioConverter(from: source, to: format)
            converters[key] = made
            return made
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / source.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if let error { throw error }
        if output.frameLength > 0 {
            try file.write(from: output)
            frames += AVAudioFramePosition(output.frameLength)
        }
    }

    // Запасной сигнал конца: у некоторых голосов пустой буфер не приходит.
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.finish(nil) }
    }
}

/// M4B из PCM-файла: AAC и дорожка глав (текстовая дорожка QuickTime, связанная
/// с аудио как `chapterList`) — её читают «Книги», плееры и `AudiobookLoader`.
public enum M4BWriter {
    public struct Chapter: Sendable, Equatable {
        public let title: String
        public let start: Double

        public init(title: String, start: Double) {
            self.title = title
            self.start = start
        }
    }

    public struct Metadata: Sendable {
        public var title: String
        public var author: String
        public var narrator: String?
        public var cover: Data?
        public var language: String?

        public init(title: String, author: String, narrator: String? = nil, cover: Data? = nil, language: String? = nil) {
            self.title = title
            self.author = author
            self.narrator = narrator
            self.cover = cover
            self.language = language
        }
    }

    /// Свести PCM в M4B. `chapters` — начала глав в секундах по возрастанию.
    public static func write(pcm: URL, chapters: [Chapter], metadata: Metadata, to output: URL) async throws {
        try? FileManager.default.removeItem(at: output)
        let asset = AVURLAsset(url: pcm)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ExportError.empty }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: output, fileType: .m4a)
        writer.metadata = items(metadata)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: SpeechFileRenderer.sampleRate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000,
        ])
        audio.expectsMediaDataInRealTime = false
        writer.add(audio)

        let timed = Self.timed(chapters, duration: duration)
        var textInput: AVAssetWriterInput?
        var textFormat: CMFormatDescription?
        if !timed.isEmpty, let format = chapterFormat() {
            let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: format)
            input.marksOutputTrackAsEnabled = false
            if let language = metadata.language {
                input.extendedLanguageTag = language
                input.languageCode = Locale(identifier: language).language.languageCode.flatMap { code in
                    Locale.LanguageCode(code.identifier).identifier(.alpha3)
                }
            }
            if writer.canAdd(input) {
                writer.add(input)
                audio.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                textInput = input
                textFormat = format
            }
        }

        guard reader.startReading() else { throw reader.error ?? ExportError.empty }
        guard writer.startWriting() else { throw writer.error ?? ExportError.empty }
        writer.startSession(atSourceTime: .zero)

        // Аудио и главы — каждое своей очередью: писатель чередует дорожки и ждёт обе.
        let feeder = Feeder(reader: readerOutput, audio: audio, text: textInput, textFormat: textFormat, chapters: timed)
        await feeder.run()
        if reader.status == .failed { writer.cancelWriting(); throw reader.error ?? ExportError.empty }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? ExportError.empty }
    }

    public enum ExportError: Error { case empty }

    /// Главы с длительностями; пустые и за концом звука — отбрасываются.
    static func timed(_ chapters: [Chapter], duration: Double) -> [(title: String, start: Double, length: Double)] {
        let sorted = chapters.filter { $0.start < duration }.sorted { $0.start < $1.start }
        var result: [(title: String, start: Double, length: Double)] = []
        for (index, chapter) in sorted.enumerated() {
            let end = index + 1 < sorted.count ? sorted[index + 1].start : duration
            if end > chapter.start { result.append((chapter.title, chapter.start, end - chapter.start)) }
        }
        return result
    }

    private static func items(_ metadata: Metadata) -> [AVMetadataItem] {
        func item(_ key: AVMetadataKey, _ value: (NSCopying & NSObjectProtocol)?, space: AVMetadataKeySpace = .common) -> AVMetadataItem? {
            guard let value else { return nil }
            let item = AVMutableMetadataItem()
            item.keySpace = space
            item.key = key.rawValue as NSString
            item.value = value
            return item
        }
        return [
            item(.commonKeyTitle, metadata.title as NSString),
            item(.commonKeyAlbumName, metadata.title as NSString),
            item(.commonKeyArtist, metadata.author as NSString),
            item(.commonKeyCreator, metadata.author as NSString),
            item(.iTunesMetadataKeyComposer, metadata.narrator as NSString?, space: .iTunes),
            item(.commonKeyArtwork, metadata.cover as NSData?),
        ].compactMap { $0 }
    }

    /// Формат текстовой дорожки 3GPP — минимальный набор, без которого запись падает.
    static func chapterFormat() -> CMFormatDescription? {
        let color: [CFString: Any] = [
            kCMTextFormatDescriptionColor_Red: 0, kCMTextFormatDescriptionColor_Green: 0,
            kCMTextFormatDescriptionColor_Blue: 0, kCMTextFormatDescriptionColor_Alpha: 255,
        ]
        let extensions: [CFString: Any] = [
            kCMTextFormatDescriptionExtension_DisplayFlags: 0,
            kCMTextFormatDescriptionExtension_BackgroundColor: color,
            kCMTextFormatDescriptionExtension_DefaultTextBox: [
                kCMTextFormatDescriptionRect_Top: 0, kCMTextFormatDescriptionRect_Left: 0,
                kCMTextFormatDescriptionRect_Bottom: 0, kCMTextFormatDescriptionRect_Right: 0,
            ],
            kCMTextFormatDescriptionExtension_DefaultStyle: [
                kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0,
                kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0,
                kCMTextFormatDescriptionStyle_ForegroundColor: color, kCMTextFormatDescriptionStyle_FontSize: 12,
            ],
            kCMTextFormatDescriptionExtension_HorizontalJustification: 0,
            kCMTextFormatDescriptionExtension_VerticalJustification: 0,
            kCMTextFormatDescriptionExtension_FontTable: ["1": "Sans-Serif"],
        ]
        var format: CMFormatDescription?
        CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Text, mediaSubType: kCMTextFormatType_3GText,
                                  extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        return format
    }

    /// Сэмпл главы: длина (2 байта, big-endian) и название в UTF-8.
    static func chapterSample(_ title: String, start: Double, length: Double, format: CMFormatDescription) -> CMSampleBuffer? {
        let utf8 = Array(title.utf8.prefix(1000))
        var bytes: [UInt8] = [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = bytes.withUnsafeMutableBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: raw.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: length, preferredTimescale: 1000),
                                        presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 1000),
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }

    /// Подача данных писателю по его готовности — обе дорожки сразу.
    private final class Feeder: @unchecked Sendable {
        let reader: AVAssetReaderTrackOutput
        let audio: AVAssetWriterInput
        let text: AVAssetWriterInput?
        let textFormat: CMFormatDescription?
        let chapters: [(title: String, start: Double, length: Double)]
        private var next = 0

        init(reader: AVAssetReaderTrackOutput, audio: AVAssetWriterInput, text: AVAssetWriterInput?,
             textFormat: CMFormatDescription?, chapters: [(title: String, start: Double, length: Double)]) {
            self.reader = reader
            self.audio = audio
            self.text = text
            self.textFormat = textFormat
            self.chapters = chapters
        }

        func run() async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.feedAudio() }
                if text != nil { group.addTask { await self.feedChapters() } }
            }
        }

        private func feedAudio() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                audio.requestMediaDataWhenReady(on: DispatchQueue(label: "m4b.audio")) { [self] in
                    while audio.isReadyForMoreMediaData {
                        guard let sample = reader.copyNextSampleBuffer() else {
                            audio.markAsFinished()
                            continuation.resume()
                            return
                        }
                        audio.append(sample)
                    }
                }
            }
        }

        private func feedChapters() async {
            guard let text, let textFormat else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                text.requestMediaDataWhenReady(on: DispatchQueue(label: "m4b.chapters")) { [self] in
                    while text.isReadyForMoreMediaData {
                        guard next < chapters.count else {
                            text.markAsFinished()
                            continuation.resume()
                            return
                        }
                        let chapter = chapters[next]
                        next += 1
                        if let sample = M4BWriter.chapterSample(chapter.title, start: chapter.start, length: chapter.length, format: textFormat) {
                            text.append(sample)
                        }
                    }
                }
            }
        }
    }
}
