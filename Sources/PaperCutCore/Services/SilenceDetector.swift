import Foundation

/// 基于 50Hz RMS 分贝包络的毫秒级静音/气口检测器（调节滑块无需重新跑 ASR）
public enum SilenceDetector {
    /// 检测静音段，自动融合 <40ms 的口水音毛刺，并保留用户对单段静音的手动开关/边缘微调
    public static func detect(
        in envelope: WaveformEnvelope,
        settings: SilenceSettings,
        previousGaps: [SilenceGap] = []
    ) -> [SilenceGap] {
        guard !envelope.rmsDB.isEmpty, envelope.binDuration > 0 else { return [] }

        let count = envelope.rmsDB.count
        let threshold = Float(settings.thresholdDB)
        var isSilentBin = envelope.rmsDB.map { $0 < threshold }

        // 平滑消除停顿中间 <= 2 个采样桶（<= 40ms）的轻微呼吸爆破杂音，避免长停顿被劈碎
        if count >= 5 {
            for i in 1..<(count - 2) {
                if !isSilentBin[i] && isSilentBin[i - 1] && isSilentBin[i + 1] {
                    isSilentBin[i] = true
                } else if !isSilentBin[i] && !isSilentBin[i + 1] && isSilentBin[i - 1] && isSilentBin[i + 2] {
                    isSilentBin[i] = true
                    isSilentBin[i + 1] = true
                }
            }
        }

        let paddingSec = max(0, settings.paddingMs / 1000.0)
        let minCutSpan = 0.06

        var results: [SilenceGap] = []
        var idx = 0

        while idx < count {
            guard isSilentBin[idx] else {
                idx += 1
                continue
            }
            let startBin = idx
            while idx < count && isSilentBin[idx] {
                idx += 1
            }
            let endBin = idx

            let rawStart = Double(startBin) * envelope.binDuration
            let rawEnd = min(envelope.totalDuration, Double(endBin) * envelope.binDuration)
            let rawDuration = rawEnd - rawStart

            guard rawDuration >= settings.minDuration else { continue }

            let paddedStart = rawStart + paddingSec
            let paddedEnd = rawEnd - paddingSec
            guard paddedEnd - paddedStart >= minCutSpan else { continue }

            let center = (rawStart + rawEnd) * 0.5
            let matchedOld = previousGaps.first { old in
                let oldCenter = (old.rawStart + old.rawEnd) * 0.5
                return abs(oldCenter - center) < max(0.25, rawDuration * 0.45)
            }

            let manualStart = matchedOld?.manualStartDelta ?? 0
            let manualEnd = matchedOld?.manualEndDelta ?? 0

            let finalStart = min(max(rawStart, paddedStart + manualStart), rawEnd - minCutSpan)
            let finalEnd = max(finalStart + minCutSpan, min(rawEnd, paddedEnd + manualEnd))

            let isCut: Bool
            if let matchedOld {
                isCut = settings.autoCutSilences ? matchedOld.isCut : false
            } else {
                isCut = settings.autoCutSilences
            }

            results.append(
                SilenceGap(
                    id: matchedOld?.id ?? UUID(),
                    rawStart: rawStart,
                    rawEnd: rawEnd,
                    effectiveStart: finalStart,
                    effectiveEnd: finalEnd,
                    isCut: isCut,
                    manualStartDelta: manualStart,
                    manualEndDelta: manualEnd
                )
            )
        }

        return results
    }
}
