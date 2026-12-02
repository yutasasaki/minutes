import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import MinutesCore

@Suite("録音時計と音声形式")
struct AudioClockTests {
    @Test("実録音のプロセス ID を含む旧 manifest が往復できる")
    func processMetadata() throws {
        let json = Data(#"{"object_id":152,"pid":1234,"bundle_id":"com.example.browser.helper","parent_pid":123,"is_running_output":true,"is_running_input":false}"#.utf8)
        let process = try JSONCoding.decoder().decode(AudioProcessInfo.self, from: json)
        #expect(process.objectID == 152)
        #expect(process.bundleID == "com.example.browser.helper")
        #expect(process.parentPID == 123)
        var manifest = makeManifest(stats: brokenStats())
        manifest.tappedProcesses = [process]
        let decoded = try JSONCoding.decoder().decode(RecordingManifest.self, from: JSONCoding.encoder().encode(manifest))
        #expect(decoded.tappedProcesses == [process])
    }

    @Test("24 kHz を 48 kHz と誤認しても、連続 sampleTime と独立に異常を検知し、実測のレートに合わせ直して続ける")
    func wrongRate() {
        let failures = Mutex<[CaptureFailure]>([])
        let events = Mutex<[String]>([])
        let t0 = HostClock.now()
        let pipeline = TrackPipeline(name: "system", timelineStartHostTime: t0, archiveURL: nil, sttURL: nil,
                                     onFailure: { f in failures.withLock { $0.append(f) } },
                                     onEvent: { e in events.withLock { $0.append(e) } })
        for i in 0..<200 {
            pipeline.enqueue(PCMChunk(channels: [Array(repeating: 0.1, count: 480)], sampleRate: 48_000,
                                      hostTime: t0 + HostClock.hostTime(fromSeconds: Double(i) * 0.02), sampleTime: Double(i * 480)))
        }
        let stats = pipeline.finish()
        #expect(stats.failure == nil)
        #expect(failures.withLock { $0.isEmpty })
        #expect(abs((stats.observedSampleRate ?? 0) - 24_000) < 1)
        #expect(stats.sourceSampleRate == 24_000)
        #expect(stats.reportedSampleRate == 48_000)
        #expect(stats.rateCorrections == 1)
        // 4 秒の入力が 4 秒の音声になり、ホスト時計とずれない。
        #expect(abs(stats.writtenSeconds - 4) < 0.05)
        #expect(abs(stats.driftSeconds ?? 999) < 0.05)
        #expect(events.withLock { $0.count } == 1)
    }

    @Test("合わせ直す先は実測に近い標準のレート。ありえない実測では合わせ直さない")
    func correctedRate() {
        typealias Mismatch = AudioClockMonitor.Mismatch
        #expect(Mismatch(labeledRate: 48_000, measuredRate: 44_099.67).correctedRate == 44_100)
        #expect(Mismatch(labeledRate: 44_100, measuredRate: 47_960).correctedRate == 48_000)
        #expect(Mismatch(labeledRate: 48_000, measuredRate: 16_050).correctedRate == 16_000)
        #expect(Mismatch(labeledRate: 48_000, measuredRate: 30_000.4).correctedRate == 30_000)
        #expect(Mismatch(labeledRate: 48_000, measuredRate: 5_000).correctedRate == nil)
        #expect(Mismatch(labeledRate: 48_000, measuredRate: .nan).correctedRate == nil)
    }

    @Test("44.1 kHz で届く音声を 48 kHz と名乗られても録音を止めず、ファイルの長さ・音程・ライブの時計が合う（M2 の内蔵スピーカー）",
          arguments: ["system", "mic"])
    func builtInSpeakerMislabeled(track: String) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = root.appendingPathComponent("\(track)_16k.wav")
        let aac = root.appendingPathComponent("\(track).m4a")
        let t0 = HostClock.now()
        let pipeline = TrackPipeline(name: track, timelineStartHostTime: t0, archiveURL: aac, sttURL: wav, liveBufferLimit: 10_000)
        let consumer = liveEnd(of: pipeline)
        var feed = SyntheticClock(t0: t0, hostOffset: 0.1)
        feed.send(to: pipeline, seconds: 10, actualRate: 44_100, labeledRate: 48_000)
        let stats = pipeline.finish()
        #expect(stats.failure == nil)
        #expect(stats.rateCorrections == 1)
        #expect(stats.sourceSampleRate == 44_100)
        #expect(stats.reportedSampleRate == 48_000)
        #expect(stats.archiveSampleRate == 48_000)
        #expect(abs(stats.driftSeconds ?? 999) < 0.05)
        let duration = try AudioFileTools.duration(of: wav)
        #expect(abs(duration - 10.1) < 0.05)
        #expect(abs(try AudioFileTools.duration(of: aac) - 10.1) < 0.05)
        #expect(abs(await consumer.value - 10.1) < 0.05)
        try RecordingAudioValidation.validate(stats: stats, fileDuration: duration, recordingDuration: 10.1)
        // 合わせ直した後（3 秒目以降）の音程が 440 Hz に戻っている。
        let samples = try AudioFileTools.loadMono16k(wav)
        let tail = Array(samples[48_000..<160_000])
        let crossings = zip(tail, tail.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
        #expect(abs(crossings - 3080) < 15)
    }

    @Test("録音中にクロックの機器のレートが変わっても（48 → 44.1 → 48 kHz、名乗るレートは 48 kHz のまま）止めずに時間軸を保つ")
    func clockRateChangesMidRecording() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = root.appendingPathComponent("system_16k.wav")
        let t0 = HostClock.now()
        let pipeline = TrackPipeline(name: "system", timelineStartHostTime: t0, archiveURL: nil, sttURL: wav, liveBufferLimit: 10_000)
        let consumer = liveEnd(of: pipeline)
        var feed = SyntheticClock(t0: t0, hostOffset: 0)
        feed.send(to: pipeline, seconds: 5, actualRate: 48_000, labeledRate: 48_000)
        feed.send(to: pipeline, seconds: 8, actualRate: 44_100, labeledRate: 48_000)
        feed.send(to: pipeline, seconds: 7, actualRate: 48_000, labeledRate: 48_000)
        let stats = pipeline.finish()
        #expect(stats.failure == nil)
        #expect(stats.rateCorrections == 2)
        #expect(stats.sourceSampleRate == 48_000)
        #expect(stats.reportedSampleRate == nil)
        #expect(abs(stats.driftSeconds ?? 999) < 0.05)
        let duration = try AudioFileTools.duration(of: wav)
        #expect(abs(duration - 20) < 0.05)
        #expect(abs(await consumer.value - 20) < 0.05)
        try RecordingAudioValidation.validate(stats: stats, fileDuration: duration, recordingDuration: 20)
    }

    @Test("小さな入力の間に大きな入力（欠落を埋める無音など）を挟んでも、変換器が音声を取りこぼさない",
          arguments: [4_800, 7_166, 44_100])
    func resamplerKeepsLargeInput(frames: Int) throws {
        for rate in [24_000.0, 44_100.0, 48_000.0] {
            let resampler = try #require(Resampler(outputSampleRate: AudioFileTools.sttSampleRate))
            var output = 0
            var input = 0
            for size in Array(repeating: 441, count: 10) + [frames] + Array(repeating: 441, count: 300) {
                let buffer = try #require(PCMChunk.monoBuffer(samples: Array(repeating: 0.1, count: size), sampleRate: rate))
                output += Int(try resampler.convert(buffer).frameLength)
                input += size
            }
            output += Int(resampler.flush()?.frameLength ?? 0)
            #expect(abs(Double(output) - Double(input) * AudioFileTools.sttSampleRate / rate) <= 2, "\(rate) Hz")
        }
    }

    /// 実際のレート（actualRate）で進むホスト時計に合わせて、名乗るレート（labeledRate）を付けた 10 ms のチャンクを送る。
    /// sampleTime は機器のフレームで連続する（Core Audio の IO と同じ）。音は 440 Hz の正弦波。
    private struct SyntheticClock {
        let t0: UInt64
        var hostOffset: Double
        var sampleTime = 0.0
        var phase = 0.0

        mutating func send(to pipeline: TrackPipeline, seconds: Double, actualRate: Double, labeledRate: Double) {
            let frames = Int(actualRate / 100)
            for _ in 0..<Int(seconds * 100) {
                let tone = (0..<frames).map { i in Float(0.25 * sin(phase + 2 * Double.pi * 440 * Double(i) / actualRate)) }
                phase += 2 * Double.pi * 440 * Double(frames) / actualRate
                pipeline.enqueue(PCMChunk(channels: [tone], sampleRate: labeledRate,
                                          hostTime: t0 + HostClock.hostTime(fromSeconds: hostOffset), sampleTime: sampleTime))
                hostOffset += Double(frames) / actualRate
                sampleTime += Double(frames)
            }
        }
    }

    /// ライブのストリームが隙間なく続くことを確かめ、最後の時刻を返す。
    private func liveEnd(of pipeline: TrackPipeline) -> Task<Double, Never> {
        Task {
            var end = 0.0
            for await chunk in pipeline.chunks {
                #expect(abs(chunk.startTime - end) < 0.001)
                end = chunk.startTime + Double(chunk.samples.count) / chunk.sampleRate
            }
            return end
        }
    }

    @Test("正常なクロック・欠落・時刻リセットを速度異常と誤認しない")
    func clockResets() {
        var monitor = AudioClockMonitor()
        let t0 = HostClock.now()
        var host = 0.0
        var sample = 0.0
        for i in 0..<600 {
            if i == 130 { host += 0.3; sample += 7_200 }
            if i == 300 { host += 2; sample = 0 }
            let chunk = PCMChunk(channels: [Array(repeating: 0.1, count: 480)], sampleRate: 24_000,
                                 hostTime: t0 + HostClock.hostTime(fromSeconds: host), sampleTime: sample)
            #expect(monitor.observe(chunk) == nil)
            host += 0.02
            sample += 480
        }
        #expect(abs((monitor.observedSampleRate ?? 0) - 24_000) < 1)
    }

    @Test("48 → 24 → 48 kHz で WAV の長さ・音程とライブ時計を保つ")
    func rateChanges() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = root.appendingPathComponent("system_16k.wav")
        let aac = root.appendingPathComponent("system.m4a")
        let t0 = HostClock.now()
        let pipeline = TrackPipeline(name: "system", timelineStartHostTime: t0, archiveURL: aac, sttURL: wav)
        let consumer = Task { () -> Double in
            var end = 0.0
            for await chunk in pipeline.chunks {
                #expect(abs(chunk.startTime - end) < 0.001)
                end = chunk.startTime + Double(chunk.samples.count) / chunk.sampleRate
            }
            return end
        }
        for (phase, rate) in [48_000.0, 24_000.0, 48_000.0].enumerated() {
            for i in 0..<20 {
                let frames = Int(rate / 10)
                let tone = (0..<frames).map { Float(0.25 * sin(2 * Double.pi * 440 * Double($0) / rate)) }
                pipeline.enqueue(PCMChunk(channels: [tone], sampleRate: rate,
                                          hostTime: t0 + HostClock.hostTime(fromSeconds: Double(phase * 2) + Double(i) / 10), sampleTime: Double(i * frames)))
            }
        }
        let stats = pipeline.finish()
        #expect(stats.failure == nil)
        #expect(stats.formatChanges == 2)
        #expect(abs(stats.driftSeconds ?? 999) < 0.01)
        #expect(abs(try AudioFileTools.duration(of: wav) - 6) < 0.02)
        #expect(abs(try AudioFileTools.duration(of: aac) - 6) < 0.02)
        #expect(abs(await consumer.value - 6) < 0.02)
        let samples = try AudioFileTools.loadMono16k(wav)
        let crossings = zip(samples, samples.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
        #expect(abs(crossings - 2640) < 15)
    }

    @Test("実バッファの interleaved / planar を検証し、異なるレイアウトを拒否", arguments: [false, true])
    func bufferLayout(interleaved: Bool) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 2, interleaved: interleaved))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        for i in 0..<4 {
            if interleaved { buffer.floatChannelData![0][i * 2] = Float(i); buffer.floatChannelData![0][i * 2 + 1] = Float(-i) }
            else { buffer.floatChannelData![0][i] = Float(i); buffer.floatChannelData![1][i] = Float(-i) }
        }
        var info = ProcessTap.StreamInfo(sampleRate: 24_000, channels: 2, isNonInterleaved: !interleaved, isFloat: true, bitsPerChannel: 32, bufferIndex: 0, aggregateInputStreamCount: 1)
        #expect(try ProcessTap.decodeInput(buffer.audioBufferList, info: info) == [[0, 1, 2, 3], [0, -1, -2, -3]])
        info.bufferIndex = 2
        #expect(throws: AudioCaptureError.self) { try ProcessTap.decodeInput(buffer.audioBufferList, info: info) }
        info.bufferIndex = 0
        info.channels = 3
        #expect(throws: AudioCaptureError.self) { try ProcessTap.decodeInput(buffer.audioBufferList, info: info) }
    }

    @Test("機器入力の後ろの stereo tap を stream 数と buffer 数を混同せず特定")
    func aggregateLayout() throws {
        let monoFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))
        let stereoFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 2, interleaved: false))
        let mono = withExtendedLifetime(monoFormat) { monoFormat.streamDescription.pointee }
        let stereo = withExtendedLifetime(stereoFormat) { stereoFormat.streamDescription.pointee }
        let oneStream = try ProcessTap.streamInfo(formats: [mono, stereo], tapChannels: 2)
        #expect(oneStream.bufferIndex == 1)
        #expect(oneStream.channels == 2)
        #expect(oneStream.isNonInterleaved)
        let split = try ProcessTap.streamInfo(formats: [stereo, mono, mono], tapChannels: 2)
        #expect(split.bufferIndex == 2)
        #expect(split.channels == 2)
        #expect(split.isNonInterleaved)
        #expect(throws: AudioCaptureError.self) { try ProcessTap.streamInfo(formats: [mono], tapChannels: 2) }
    }

    @Test("tap ストリームが 48 kHz と報告しても、aggregate が 44.1 kHz で動くならそのレートをラベルにする")
    func aggregateRateWins() throws {
        let tapFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let tap = withExtendedLifetime(tapFormat) { tapFormat.streamDescription.pointee }
        let mismatched = try ProcessTap.streamInfo(formats: [tap], tapChannels: 2, deviceSampleRate: 44_100)
        #expect(mismatched.sampleRate == 44_100)
        #expect(mismatched.reportedStreamSampleRate == 48_000)
        let matched = try ProcessTap.streamInfo(formats: [tap], tapChannels: 2, deviceSampleRate: 48_000)
        #expect(matched.sampleRate == 48_000)
        #expect(matched.reportedStreamSampleRate == nil)
        // 実レートを読めなかったときは従来どおり virtualFormat を使う。
        for unreadable in [nil, 0, .nan] as [Double?] {
            #expect(try ProcessTap.streamInfo(formats: [tap], tapChannels: 2, deviceSampleRate: unreadable).sampleRate == 48_000)
        }
    }

    @Test("内蔵スピーカー（44.1 kHz）をクロックにした実レートのラベルなら、検証で止めない")
    func builtInSpeakerClock() {
        var monitor = AudioClockMonitor()
        let t0 = HostClock.now()
        for i in 0..<300 {
            let chunk = PCMChunk(channels: [Array(repeating: 0.1, count: 441)], sampleRate: 44_100,
                                 hostTime: t0 + HostClock.hostTime(fromSeconds: Double(i) * 0.01), sampleTime: Double(i * 441))
            #expect(monitor.observe(chunk) == nil)
        }
        #expect(abs((monitor.observedSampleRate ?? 0) - 44_100) < 1)
    }

    @Test("旧 manifest の半分の音声を正常とせず、空でない WAV でも STT 前に止める")
    func rejectLegacyRecording() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stats = brokenStats()
        var manifest = makeManifest(stats: stats)
        // 新 optional フィールドのない旧録音でも読み取れる。
        manifest.tracks["system"]?.observedSampleRate = nil
        try manifest.write(to: root)
        try AudioFileTools.writeWAV(samples: Array(repeating: 0.1, count: 48_000), sampleRate: 16_000, to: root.appendingPathComponent("system_16k.wav"))
        let store = try Store.inMemory()
        let meeting = try store.createMeeting(MeetingRecord(title: "bad clock", startedAt: Date(), privacyMode: .cloudOk, status: .finalizing, audioDir: root.path))
        let pipeline = PostProcessPipeline(store: store, providers: PipelineProviders(cloud: nil, local: FakeTranscriber(id: "fake", runsLocally: true, segments: []), summarizer: nil, exportDirectory: root.appendingPathComponent("export")))
        // 2 秒の許容差を超える、本番同等の 2 倍のずれ。
        manifest.tracks["system"]?.lastChunkTimelineEnd = 100
        manifest.durationSeconds = 100
        try manifest.write(to: root)
        await #expect(throws: CaptureFailure.self) { try await pipeline.run(meetingId: meeting.id) }
        #expect(try store.latestRun(meetingId: meeting.id, step: "transcribe_final")?.runStatus == .invalidated)
        #expect(try store.latestRun(meetingId: meeting.id, step: "finalize_audio")?.runStatus == .failed)
        #expect(try store.meeting(id: meeting.id)?.meetingStatus == .failed)
        var healthy = stats
        healthy.lastChunkTimelineEnd = healthy.writtenSeconds
        try RecordingAudioValidation.validate(stats: healthy, fileDuration: 3, recordingDuration: 3.1)
        #expect(throws: CaptureFailure.self) { try RecordingAudioValidation.validate(stats: healthy, fileDuration: 30) }
    }

    @Test("回復は先頭無音を維持し、原本・既存出力を上書きしない")
    func repairCopy() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original")
        let output = root.appendingPathComponent("repaired")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let original = source.appendingPathComponent("system.m4a")
        let samples = Array(repeating: Float(0), count: 48_000) + (0..<96_000).map { Float(0.25 * sin(2 * Double.pi * 440 * Double($0) / 24_000)) }
        try AudioFileTools.writeAAC(samples: samples, sampleRate: 48_000, to: original, bitrate: 64_000)
        try makeManifest(stats: brokenStats()).write(to: source)
        let before = try Data(contentsOf: original)
        #expect(throws: AudioCaptureError.self) { try RecordingRateRepair.prepareCopy(source: source, destination: output, track: "system", actualSampleRate: 16_000) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        try RecordingRateRepair.prepareCopy(source: source, destination: output, track: "system", actualSampleRate: 24_000)
        let repaired = try AudioFileTools.loadMono16k(output.appendingPathComponent("system_16k.wav"))
        #expect(abs(Double(repaired.count) / 16_000 - 5) < 0.02)
        #expect(AudioLevel.rmsDB(Array(repaired.prefix(15_000))) < -70)
        let crossings = zip(repaired.dropFirst(16_100), repaired.dropFirst(16_101)).filter { $0.0 <= 0 && $0.1 > 0 }.count
        #expect(abs(crossings - 1760) < 25)
        #expect(try Data(contentsOf: original) == before)
        #expect(try RecordingManifest.read(from: source).tracks["system"]?.sourceSampleRate == 48_000)
        #expect(throws: AudioCaptureError.self) { try RecordingRateRepair.prepareCopy(source: source, destination: output, track: "system", actualSampleRate: 24_000) }
    }

    private func brokenStats() -> TrackStatsSnapshot {
        TrackStatsSnapshot(name: "system", sourceSampleRate: 48_000, sourceChannels: 1, archiveSampleRate: 48_000,
                           receivedFrames: 96_000, receivedSeconds: 2, writtenSeconds: 3, firstChunkOffsetSeconds: 1,
                           gapCount: 0, gapSeconds: 0, overlapCount: 0, overlapSeconds: 0, formatChanges: 0,
                           lastRmsDb: -20, intervalPeakRmsDb: -20, activeSeconds: 2, lastChunkTimelineEnd: 5)
    }

    private func makeManifest(stats: TrackStatsSnapshot) -> RecordingManifest {
        RecordingManifest(schemaVersion: 1, id: UUID().uuidString, title: "test", startedAt: Date(), endedAt: Date(), durationSeconds: 5,
                          targetBundleIdentifiers: [], allSystemAudio: false, tappedProcesses: [], clockDevice: nil, micDevice: nil, tapStream: nil,
                          files: ["system_archive": "system.m4a", "system_stt": "system_16k.wav"], tracks: ["system": stats], resourceUsage: nil, events: [])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("minutes-clock-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
