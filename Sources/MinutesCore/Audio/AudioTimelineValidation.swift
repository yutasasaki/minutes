import Foundation

/// デバイスのサンプル時計とホスト時計を独立に比較する。
/// フレーム欠落・時刻リセット・形式変更の区間は速度推定に使わない。
struct AudioClockMonitor {
    /// 入力が名乗るレートと、ホスト時計で測った実際の速さが続けて食い違った。
    struct Mismatch: Equatable, Sendable {
        var labeledRate: Double
        var measuredRate: Double

        /// 合わせ直す先のレート。実測に 1% 以内で近い標準のレートがあればそれ、なければ実測（整数に丸める）。
        /// 実測がありえない値（8 kHz 未満・192 kHz 超）のときは nil（合わせ直さない）。
        var correctedRate: Double? {
            guard measuredRate.isFinite, measuredRate >= 8_000, measuredRate <= 192_000 else { return nil }
            let nearest = Self.standardRates.min { abs($0 / measuredRate - 1) < abs($1 / measuredRate - 1) }
            if let nearest, abs(nearest / measuredRate - 1) <= 0.01 { return nearest }
            return measuredRate.rounded()
        }

        static let standardRates: [Double] = [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    }

    private var previous: (host: Double, sample: Double, frames: Int, rate: Double)?
    private var windowHost = 0.0
    private var windowFrames = 0.0
    private var mismatchedWindows = 0
    private(set) var observedSampleRate: Double?

    mutating func observe(_ chunk: PCMChunk) -> Mismatch? {
        guard chunk.hostTime != 0, chunk.sampleTime.isFinite else {
            reset()
            return nil
        }
        let host = HostClock.seconds(fromHostTime: chunk.hostTime)
        defer { previous = (host, chunk.sampleTime, chunk.frameCount, chunk.sampleRate) }
        guard let last = previous, last.rate == chunk.sampleRate else {
            reset()
            return nil
        }
        let elapsed = host - last.host
        let frames = chunk.sampleTime - last.sample
        guard elapsed > 0, elapsed < 0.5, abs(frames - Double(last.frames)) < 0.5 else {
            reset()
            return nil
        }
        windowHost += elapsed
        windowFrames += frames
        guard windowHost >= 1 else { return nil }
        let measured = windowFrames / windowHost
        observedSampleRate = measured
        windowHost = 0
        windowFrames = 0
        if abs(measured / chunk.sampleRate - 1) > 0.02 {
            mismatchedWindows += 1
        } else {
            mismatchedWindows = 0
        }
        guard mismatchedWindows >= 2 else { return nil }
        mismatchedWindows = 0
        return Mismatch(labeledRate: chunk.sampleRate, measuredRate: measured)
    }

    private mutating func reset() {
        previous = nil
        windowHost = 0
        windowFrames = 0
        mismatchedWindows = 0
    }
}

/// manifest がないインポート音声では、実時間を推測しない。
/// 録音済み manifest があるときは失敗記録・時計・実ファイル長を照合する。
public enum RecordingAudioValidation {
    /// `recordingDuration` は `RecordingManifest.durationForValidation` を渡す（入力が止まって止めた録音では nil）。
    public static func validate(stats: TrackStatsSnapshot, fileDuration: Double? = nil, recordingDuration: Double? = nil) throws {
        // 書き込み・変換・時計の失敗は、ファイルが壊れているかもしれないので先へ進めない。
        // 監視が「音声が届かない」と止めた録音は、止まるまでのファイルが正常なので、長さの照合だけを行う。
        if let failure = stats.failure, !failure.isInputStall { throw failure }
        if let lastAudio = stats.lastChunkTimelineEnd, lastAudio > 0 {
            // 途切れたまま終わったトラックは、停止時に末尾を無音で埋めている（SPEC §4.3）。
            let end = lastAudio + (stats.tailPaddingSeconds ?? 0)
            try check(actual: stats.writtenSeconds, expected: end, track: stats.name, detail: "音声の長さと録音時計")
            if let recordingDuration, recordingDuration > 0 {
                try check(actual: end, expected: recordingDuration, track: stats.name, detail: "最終音声と録音終了時刻")
            }
        }
        if let fileDuration {
            try check(actual: fileDuration, expected: stats.writtenSeconds, track: stats.name, detail: "保存ファイルと書き込み時間")
        }
    }

    private static func check(actual: Double, expected: Double, track: String, detail: String) throws {
        // AAC の端数、開始/停止処理の遅れ、小さなクロック偏差は許容する。
        let tolerance = max(2, expected * 0.005)
        guard actual.isFinite, expected.isFinite, abs(actual - expected) <= tolerance else {
            throw CaptureFailure(track: track, operation: "録音品質の検証", message: String(format: "%@が一致しません（%.2f 秒 / %.2f 秒）。原音を保持しました。速度・欠落を確認してから再処理してください。", detail, actual, expected))
        }
    }
}

extension RecordingManifest {
    /// 監視が「音声が届かない」と判断して止めた録音なら、その記録（`tracks` のどれか 1 つに付いている）。
    public var inputStall: CaptureFailure? {
        tracks.values.compactMap(\.failure).first(where: \.isInputStall)
    }

    /// 「最終音声と録音終了時刻」の照合に使う録音の長さ。入力が止まって止めた録音では照合しない（nil）:
    /// 末尾を無音で埋めておらず、最後の音声から停止まで監視の 5 秒より長くあく（スリープで停止が遅れると数時間）。
    /// その場合も、各トラックの長さと録音時計、保存ファイルの長さは照合する。
    public var durationForValidation: Double? { inputStall == nil ? durationSeconds : nil }
}
