import Foundation
import CoreGraphics

/// 1024px 主体焦平面多尺度锐度与曝光分析器：
/// - 在 1024px 灰度图上划分 6×6 空间分块，过滤纯平天空/白墙块后取最高前 25% 主体焦平面块；
/// - 联合评估 1024px 高频拉普拉斯方差与 1024px/512px 双尺度高频增益比，
///   准确检出真实失焦/手抖拖影，同时避免误杀浅景深虚化人像或清晰夜景/高调图。
public enum FocusSharpnessAnalyzer {
    public static let severeBlurSharpnessThreshold: Double = 42.0
    public static let defocusSharpnessCeiling: Double = 135.0
    public static let defocusFineToCoarseRatio: Double = 0.36

    public static func analyze(_ image: CGImage) -> (sharpness: Double, exposureScore: Double, exposureFlag: String, isFocusBlurry: Bool)? {
        let w = max(8, image.width)
        let h = max(8, image.height)
        guard let finePixels = renderGrayscale(image, width: w, height: h) else { return nil }

        let total = Double(max(1, w * h))
        var darkCount = 0
        var brightCount = 0
        var lumaSum = 0.0
        for p in finePixels {
            lumaSum += Double(p)
            if p < 18 {
                darkCount += 1
            } else if p > 242 {
                brightCount += 1
            }
        }
        let darkRatio = Double(darkCount) / total
        let brightRatio = Double(brightCount) / total
        let meanLuma = lumaSum / total

        let exposureFlag: String
        if darkRatio > 0.78 && meanLuma < 28.0 {
            exposureFlag = "underexposed"
        } else if brightRatio > 0.78 && meanLuma > 235.0 {
            exposureFlag = "overexposed"
        } else {
            exposureFlag = "none"
        }
        let exposureScore = min(1.0, max(0.05, 1.0 - max(darkRatio, brightRatio) * 0.85))

        let cw = max(4, w / 2)
        let ch = max(4, h / 2)
        let coarsePixels = renderGrayscale(image, width: cw, height: ch)

        guard w >= 48 && h >= 48 else {
            let v = laplacianVariance(pixels: finePixels, width: w, height: h, xRange: 1..<(w - 1), yRange: 1..<(h - 1))
            return (v, exposureScore, exposureFlag, v < severeBlurSharpnessThreshold)
        }

        let grid = 6
        var tileScores: [(fineLap: Double, coarseLap: Double)] = []
        tileScores.reserveCapacity(grid * grid)

        for gy in 0..<grid {
            let y0 = max(1, (gy * h) / grid)
            let y1 = min(h - 1, ((gy + 1) * h) / grid)
            let cy0 = max(1, (gy * ch) / grid)
            let cy1 = min(ch - 1, ((gy + 1) * ch) / grid)
            for gx in 0..<grid {
                let x0 = max(1, (gx * w) / grid)
                let x1 = min(w - 1, ((gx + 1) * w) / grid)
                guard x1 - x0 >= 4, y1 - y0 >= 4 else { continue }

                let (fineLap, stdDev) = tileLaplacianAndStdDev(
                    pixels: finePixels,
                    width: w,
                    xRange: x0..<x1,
                    yRange: y0..<y1
                )
                guard stdDev >= 10.0 else { continue }

                let cx0 = max(1, (gx * cw) / grid)
                let cx1 = min(cw - 1, ((gx + 1) * cw) / grid)
                let coarseLap: Double
                if let coarsePixels, cx1 - cx0 >= 3, cy1 - cy0 >= 3 {
                    coarseLap = laplacianVariance(pixels: coarsePixels, width: cw, height: ch, xRange: cx0..<cx1, yRange: cy0..<cy1)
                } else {
                    coarseLap = fineLap
                }
                tileScores.append((fineLap, coarseLap))
            }
        }

        if tileScores.isEmpty {
            let fullVar = laplacianVariance(pixels: finePixels, width: w, height: h, xRange: 1..<(w - 1), yRange: 1..<(h - 1))
            return (fullVar, exposureScore, exposureFlag, fullVar < 22.0)
        }

        tileScores.sort { $0.fineLap > $1.fineLap }
        let topCount = max(1, min(tileScores.count, max(3, tileScores.count / 4)))
        let topSlice = tileScores.prefix(topCount)
        let focusLap = topSlice.reduce(0.0) { $0 + $1.fineLap } / Double(topCount)
        let focusCoarse = topSlice.reduce(0.0) { $0 + $1.coarseLap } / Double(topCount)
        let fineToCoarseRatio = focusLap / max(1.0, focusCoarse)

        let isFocusBlurry = (focusLap < severeBlurSharpnessThreshold)
            || (focusLap < defocusSharpnessCeiling && fineToCoarseRatio < defocusFineToCoarseRatio)

        return (focusLap, exposureScore, exposureFlag, isFocusBlurry)
    }

    public static func renderGrayscale(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered = buffer.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? buffer : nil
    }

    private static func tileLaplacianAndStdDev(
        pixels: [UInt8],
        width: Int,
        xRange: Range<Int>,
        yRange: Range<Int>
    ) -> (lapVar: Double, stdDev: Double) {
        var lapSum = 0.0
        var lapSq = 0.0
        var pixSum = 0.0
        var pixSq = 0.0
        var count = 0
        for y in yRange {
            let row = y * width
            let prev = (y - 1) * width
            let next = (y + 1) * width
            for x in xRange {
                let c = Double(pixels[row + x])
                pixSum += c
                pixSq += c * c
                let lap = -4.0 * c
                    + Double(pixels[prev + x])
                    + Double(pixels[next + x])
                    + Double(pixels[row + x - 1])
                    + Double(pixels[row + x + 1])
                lapSum += lap
                lapSq += lap * lap
                count += 1
            }
        }
        guard count > 0 else { return (0, 0) }
        let inv = 1.0 / Double(count)
        let lapMean = lapSum * inv
        let lapVar = max(0.0, lapSq * inv - lapMean * lapMean)
        let pixMean = pixSum * inv
        let stdDev = sqrt(max(0.0, pixSq * inv - pixMean * pixMean))
        return (lapVar, stdDev)
    }

    private static func laplacianVariance(
        pixels: [UInt8],
        width: Int,
        height: Int,
        xRange: Range<Int>,
        yRange: Range<Int>
    ) -> Double {
        guard xRange.lowerBound < xRange.upperBound, yRange.lowerBound < yRange.upperBound else { return 0.0 }
        var sum = 0.0
        var sumSq = 0.0
        var count = 0
        for y in yRange {
            let row = y * width
            let prev = (y - 1) * width
            let next = (y + 1) * width
            for x in xRange {
                let c = Double(pixels[row + x])
                let lap = -4.0 * c
                    + Double(pixels[prev + x])
                    + Double(pixels[next + x])
                    + Double(pixels[row + x - 1])
                    + Double(pixels[row + x + 1])
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }
        guard count > 0 else { return 0.0 }
        let mean = sum / Double(count)
        return max(0.0, sumSq / Double(count) - mean * mean)
    }
}
