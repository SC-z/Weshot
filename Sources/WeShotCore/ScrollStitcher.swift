import CoreGraphics
import Foundation

public enum ScrollStitcherError: Error, Equatable, LocalizedError, Sendable {
    case emptyFrames
    case invalidConfiguration(String)
    case widthMismatch(frameIndex: Int, expected: Int, actual: Int)
    case overlapSearchRangeEmpty(frameIndex: Int, minimum: Int, maximum: Int)
    case overlapNotFound(frameIndex: Int, bestError: Double, allowedError: Double)
    case ambiguousOverlap(frameIndex: Int, first: Int, second: Int)
    case noNewContent(frameIndex: Int)
    case frameSizeChanged(frameIndex: Int)
    case pixelConversionFailed(frameIndex: Int)
    case outputTooLarge
    case outputCreationFailed

    public var errorDescription: String? {
        switch self {
        case .emptyFrames:
            return "滚动截图至少需要一帧图像。"
        case let .invalidConfiguration(message):
            return "滚动拼接参数无效：\(message)"
        case let .widthMismatch(index, expected, actual):
            return "第 \(index + 1) 帧宽度为 \(actual) 像素，预期为 \(expected) 像素。"
        case let .overlapSearchRangeEmpty(index, minimum, maximum):
            return "第 \(index + 1) 帧没有可搜索的重叠范围（\(minimum)...\(maximum) 像素）。"
        case let .overlapNotFound(index, bestError, allowedError):
            return "第 \(index + 1) 帧无法对齐（最佳误差 \(bestError)，允许误差 \(allowedError)）。"
        case let .ambiguousOverlap(index, first, second):
            return "第 \(index + 1) 帧存在歧义重叠（\(first) 或 \(second) 像素）。"
        case let .noNewContent(index):
            return "第 \(index + 1) 帧与上一帧相同，没有新增滚动内容。"
        case let .frameSizeChanged(index):
            return "第 \(index + 1) 帧尺寸发生变化（可能切换了显示器或缩放）。"
        case let .pixelConversionFailed(index):
            return "第 \(index + 1) 帧无法转换为 RGBA 像素。"
        case .outputTooLarge:
            return "滚动截图总尺寸过大。"
        case .outputCreationFailed:
            return "无法创建滚动截图结果图像。"
        }
    }
}

public struct ScrollOverlap: Equatable, Sendable {
    public let pixels: Int
    /// Maximum of whole-region and content-edge mean RGB error, in `0 ... 255`.
    public let meanAbsoluteError: Double

    public init(pixels: Int, meanAbsoluteError: Double) {
        self.pixels = pixels
        self.meanAbsoluteError = meanAbsoluteError
    }
}

public struct ScrollStitchResult {
    public let image: CGImage
    /// One item for every frame after the first.
    public let overlaps: [ScrollOverlap]

    public init(image: CGImage, overlaps: [ScrollOverlap]) {
        self.image = image
        self.overlaps = overlaps
    }
}

/// Estimates vertical overlap between equal-width screenshots and appends only
/// the newly revealed rows from each subsequent frame.
public struct ScrollStitcher: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var minimumOverlapPixels: Int
        public var maximumOverlapFraction: Double
        public var maximumMeanAbsoluteError: Double
        public var sampledRowsPerCandidate: Int
        public var sampledColumns: Int

        public init(
            minimumOverlapPixels: Int = 12,
            maximumOverlapFraction: Double = 1,
            maximumMeanAbsoluteError: Double = 8,
            sampledRowsPerCandidate: Int = 64,
            sampledColumns: Int = 96
        ) {
            self.minimumOverlapPixels = minimumOverlapPixels
            self.maximumOverlapFraction = maximumOverlapFraction
            self.maximumMeanAbsoluteError = maximumMeanAbsoluteError
            self.sampledRowsPerCandidate = sampledRowsPerCandidate
            self.sampledColumns = sampledColumns
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public func stitch(_ frames: [CGImage]) throws -> ScrollStitchResult {
        guard let firstFrame = frames.first else {
            throw ScrollStitcherError.emptyFrames
        }
        for (index, frame) in frames.enumerated().dropFirst() where frame.width != firstFrame.width {
            throw ScrollStitcherError.widthMismatch(
                frameIndex: index,
                expected: firstFrame.width,
                actual: frame.width
            )
        }
        let session = try ScrollStitchSession(first: firstFrame, stitcher: self)
        let overlaps = try frames.dropFirst().map { try session.append($0) }
        return ScrollStitchResult(image: try session.makeImage(), overlaps: overlaps)
    }

    /// Finds how far `next` moved relative to `previous`: positive when the page
    /// scrolled down, negative when it scrolled back up. Tries the last direction
    /// first so a steady scroll costs one search.
    fileprivate func locate(
        _ previous: RGBAImage, _ next: RGBAImage, frameIndex: Int, lastShift: Int?
    ) throws -> (shift: Int, overlap: ScrollOverlap, fixedRows: (top: Int, bottom: Int)) {
        // Exact duplicates match every overlap in flat or periodic content, so
        // classify them before any search can call them ambiguous.
        if previous.pixels == next.pixels {
            throw ScrollStitcherError.noNewContent(frameIndex: frameIndex)
        }
        let fixedRows = Self.fixedRows(previous, next)
        let height = previous.height
        func search(upward: Bool) throws -> (shift: Int, overlap: ScrollOverlap, fixedRows: (top: Int, bottom: Int)) {
            let predicted = lastShift.flatMap { $0 != 0 && ($0 < 0) == upward ? height - abs($0) : nil }
            let overlap = upward
                ? try estimateOverlap(next, previous, frameIndex: frameIndex, fixedRows: fixedRows, predicted: predicted)
                : try estimateOverlap(previous, next, frameIndex: frameIndex, fixedRows: fixedRows, predicted: predicted)
            guard overlap.pixels < height else {
                throw ScrollStitcherError.noNewContent(frameIndex: frameIndex)
            }
            let distance = height - overlap.pixels
            return (upward ? -distance : distance, overlap, fixedRows)
        }
        let upwardFirst = (lastShift ?? 0) < 0
        do {
            return try search(upward: upwardFirst)
        } catch {
            if case ScrollStitcherError.noNewContent = error { throw error }
            if let reversed = try? search(upward: !upwardFirst) { return reversed }
            throw error
        }
    }

    fileprivate func validateConfiguration() throws {
        guard configuration.minimumOverlapPixels > 0 else {
            throw ScrollStitcherError.invalidConfiguration("最小重叠必须大于 0。")
        }
        guard configuration.maximumOverlapFraction > 0,
              configuration.maximumOverlapFraction <= 1
        else {
            throw ScrollStitcherError.invalidConfiguration("最大重叠比例必须位于 (0, 1]。")
        }
        guard configuration.maximumMeanAbsoluteError >= 0,
              configuration.maximumMeanAbsoluteError.isFinite
        else {
            throw ScrollStitcherError.invalidConfiguration("像素误差必须是非负有限值。")
        }
        guard configuration.sampledRowsPerCandidate > 0,
              configuration.sampledColumns > 0
        else {
            throw ScrollStitcherError.invalidConfiguration("采样行列数必须大于 0。")
        }
    }

    private func estimateOverlap(
        _ previous: RGBAImage,
        _ next: RGBAImage,
        frameIndex: Int,
        fixedRows: (top: Int, bottom: Int),
        predicted: Int? = nil
    ) throws -> ScrollOverlap {
        let maximum = min(
            min(previous.height, next.height),
            Int((Double(min(previous.height, next.height)) * configuration.maximumOverlapFraction).rounded(.down))
        )
        let minimum = configuration.minimumOverlapPixels
        guard minimum <= maximum else {
            throw ScrollStitcherError.overlapSearchRangeEmpty(
                frameIndex: frameIndex,
                minimum: minimum,
                maximum: maximum
            )
        }

        // Frames arrive many times per second, so the scroll distance barely changes
        // between them: search near the last overlap first. A result on the window's
        // edge may have a better neighbour outside it, so only an interior hit counts.
        // Repeated content (list rows, grids) can also match inside the window when
        // the real position lies outside it, so only a near-exact hit skips the full
        // search, which sees every rival and reports genuine ambiguity.
        if let predicted {
            let radius = max(48, previous.height / 10)
            let lower = max(minimum, predicted - radius)
            let upper = min(maximum, predicted + radius)
            if lower <= upper,
               let found = try? bestOverlap(
                   in: lower ... upper, previous, next, frameIndex: frameIndex, fixedRows: fixedRows
               ),
               found.pixels != lower || lower == minimum,
               found.pixels != upper || upper == maximum,
               found.meanAbsoluteError <= configuration.maximumMeanAbsoluteError / 4 {
                return found
            }
        }
        return try bestOverlap(
            in: minimum ... maximum, previous, next, frameIndex: frameIndex, fixedRows: fixedRows
        )
    }

    private func bestOverlap(
        in range: ClosedRange<Int>,
        _ previous: RGBAImage,
        _ next: RGBAImage,
        frameIndex: Int,
        fixedRows: (top: Int, bottom: Int)
    ) throws -> ScrollOverlap {
        var sampledCandidates: [ScrollOverlap] = []
        sampledCandidates.reserveCapacity(range.count)
        for overlap in range {
            sampledCandidates.append(
                ScrollOverlap(
                    pixels: overlap,
                    meanAbsoluteError: sampledMeanAbsoluteError(
                        previous,
                        next,
                        overlap: overlap,
                        fixedRows: fixedRows
                    )
                )
            )
        }
        sampledCandidates.sort { lhs, rhs in
            if abs(lhs.meanAbsoluteError - rhs.meanAbsoluteError) > 1e-12 {
                return lhs.meanAbsoluteError < rhs.meanAbsoluteError
            }
            return lhs.pixels > rhs.pixels
        }

        let sampledBest = sampledCandidates[0]
        guard sampledBest.meanAbsoluteError <= configuration.maximumMeanAbsoluteError else {
            throw ScrollStitcherError.overlapNotFound(
                frameIndex: frameIndex,
                bestError: sampledBest.meanAbsoluteError,
                allowedError: configuration.maximumMeanAbsoluteError
            )
        }

        // Sampling is only a coarse filter. Re-score a bounded shortlist across
        // every RGB pixel so an unobserved row or column cannot produce a false
        // zero-error/full-height overlap. Keeping the shortlist fixed avoids the
        // O(width * height²) worst case of verifying every possible overlap; this
        // stage is O(maximumVerifiedCandidates * width * height).
        var verifiedCandidates: [ScrollOverlap] = []
        var bestError = Double.infinity
        for candidate in sampledCandidates.prefix(Self.maximumVerifiedCandidates) {
            // A candidate provably worse than best + 1 can be neither the best nor a
            // rival to it, so stop scoring it as soon as that is certain.
            let error = fullMeanAbsoluteError(
                previous, next, overlap: candidate.pixels, fixedRows: fixedRows,
                abandonAbove: bestError + 1
            )
            bestError = min(bestError, error)
            verifiedCandidates.append(ScrollOverlap(pixels: candidate.pixels, meanAbsoluteError: error))
        }
        verifiedCandidates.sort { lhs, rhs in
            if abs(lhs.meanAbsoluteError - rhs.meanAbsoluteError) > 1e-12 {
                return lhs.meanAbsoluteError < rhs.meanAbsoluteError
            }
            return lhs.pixels > rhs.pixels
        }

        let best = verifiedCandidates[0]
        guard best.meanAbsoluteError <= configuration.maximumMeanAbsoluteError else {
            throw ScrollStitcherError.overlapNotFound(
                frameIndex: frameIndex,
                bestError: best.meanAbsoluteError,
                allowedError: configuration.maximumMeanAbsoluteError
            )
        }
        if let equallyGood = verifiedCandidates.dropFirst().first(where: {
            // One 8-bit channel level is insufficient evidence to choose an alignment,
            // but a sliver (e.g. 18 rows against a 1200-row match) is no rival at all.
            // Neither is a neighbour a pixel or two away: on smooth content (a gradient,
            // blank space) it scores the same, and either choice looks identical.
            $0.meanAbsoluteError - best.meanAbsoluteError <= 1 && $0.pixels * 2 >= best.pixels
                && abs($0.pixels - best.pixels) > 2
        }) {
            throw ScrollStitcherError.ambiguousOverlap(
                frameIndex: frameIndex,
                first: best.pixels,
                second: equallyGood.pixels
            )
        }
        return best
    }

    private func sampledMeanAbsoluteError(
        _ previous: RGBAImage,
        _ next: RGBAImage,
        overlap: Int,
        fixedRows: (top: Int, bottom: Int)
    ) -> Double {
        let sampledColumns = min(previous.width, configuration.sampledColumns)
        return meanAbsoluteError(
            previous,
            next,
            overlap: overlap,
            rows: sampleRows(next, from: fixedRows.top, to: overlap - fixedRows.bottom),
            sampledColumns: sampledColumns,
            fixedRows: fixedRows
        )
    }

    /// Rows to score a candidate on. Prefers rows of `next` that hold content: on a
    /// sparse page, evenly spaced rows mostly land on blank space, where every
    /// shift scores alike and the true one can miss the verified shortlist.
    private func sampleRows(_ next: RGBAImage, from lower: Int, to upper: Int) -> [Int] {
        guard upper > lower else { return [] }
        let count = min(upper - lower, configuration.sampledRowsPerCandidate)
        let informative = next.contentRows
        let first = Self.lowerBound(informative, lower)
        let available = Self.lowerBound(informative, upper) - first
        // Content rows first, however few: a handful of text lines on a blank page is
        // all that tells shifts apart. Fill up with evenly spaced rows.
        let picked = min(count, available)
        var rows = (0 ..< picked).map {
            informative[first + Self.samplePosition(sample: $0, count: picked, extent: available)]
        }
        let fill = count - picked
        if fill > 0 {
            rows += (0 ..< fill).map { lower + Self.samplePosition(sample: $0, count: fill, extent: upper - lower) }
            rows.sort()
        }
        return rows
    }

    private static func lowerBound(_ sorted: [Int], _ value: Int) -> Int {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func fullMeanAbsoluteError(
        _ previous: RGBAImage,
        _ next: RGBAImage,
        overlap: Int,
        fixedRows: (top: Int, bottom: Int),
        abandonAbove: Double
    ) -> Double {
        meanAbsoluteError(
            previous,
            next,
            overlap: overlap,
            rows: Array(fixedRows.top ..< max(fixedRows.top, overlap - fixedRows.bottom)),
            sampledColumns: previous.width,
            fixedRows: fixedRows,
            abandonAbove: abandonAbove
        )
    }

    private func meanAbsoluteError(
        _ previous: RGBAImage,
        _ next: RGBAImage,
        overlap: Int,
        rows: [Int],
        sampledColumns: Int,
        fixedRows: (top: Int, bottom: Int),
        abandonAbove: Double = .infinity
    ) -> Double {
        let rowCount = rows.count
        guard rowCount > 0 else { return .infinity }
        var totalDifference: UInt64 = 0
        var edgeDifference: UInt64 = 0
        var edgeChannelCount: UInt64 = 0

        let columns = (0 ..< sampledColumns).map {
            Self.samplePosition(sample: $0, count: sampledColumns, extent: previous.width)
        }
        // Per-column totals let the worst narrow band of columns be left out: the
        // overlay scrollbar thumb moves on every frame, and on a sparse page it can
        // be most of the visible edges. A wrong alignment differs across the width.
        var columnDifference = [UInt64](repeating: 0, count: sampledColumns)
        var columnEdgeDifference = [UInt64](repeating: 0, count: sampledColumns)
        var columnEdgeCount = [UInt64](repeating: 0, count: sampledColumns)
        let band = Self.scrollbarBand(width: previous.width)
        // The result is at least (totalDifference - worst band) / all channels, so once
        // that partial lower bound passes `abandonAbove` the final error must exceed it.
        let abandonDifference = abandonAbove * Double(rowCount * sampledColumns * 3)
        var abandoned = false
        // Hot loop: unchecked buffers and precomputed edge maps; indices stay in bounds by construction.
        previous.pixels.withUnsafeBufferPointer { previousPixels in
        next.pixels.withUnsafeBufferPointer { nextPixels in
        previous.edges.withUnsafeBufferPointer { previousEdges in
        next.edges.withUnsafeBufferPointer { nextEdges in
        columns.withUnsafeBufferPointer { columns in
        columnDifference.withUnsafeMutableBufferPointer { columnDifference in
        columnEdgeDifference.withUnsafeMutableBufferPointer { columnEdgeDifference in
        columnEdgeCount.withUnsafeMutableBufferPointer { columnEdgeCount in
            for (rowSample, row) in rows.enumerated() {
                let previousRowStart = (previous.height - overlap + row) * previous.width
                let nextRowStart = row * next.width

                for (sample, column) in columns.enumerated() {
                    let previousIndex = previousRowStart + column
                    let nextIndex = nextRowStart + column
                    let previousOffset = previousIndex * 4
                    let nextOffset = nextIndex * 4
                    var difference = 0
                    for channel in 0 ..< 3 {
                        difference += abs(Int(previousPixels[previousOffset + channel]) - Int(nextPixels[nextOffset + channel]))
                    }
                    totalDifference += UInt64(difference)
                    columnDifference[sample] += UInt64(difference)
                    // White margins cannot dilute disagreement between text or other content edges.
                    if previousEdges[previousIndex] || nextEdges[nextIndex] {
                        edgeDifference += UInt64(difference)
                        edgeChannelCount += 3
                        columnEdgeDifference[sample] += UInt64(difference)
                        columnEdgeCount[sample] += 3
                    }
                }
                if Double(totalDifference) > abandonDifference, rowSample % 16 == 15 || rowSample == rowCount - 1 {
                    let worst = Self.worstBand(columns, UnsafeBufferPointer(columnDifference), width: band).difference
                    if Double(totalDifference - worst) > abandonDifference {
                        abandoned = true
                        break
                    }
                }
            }
        }}}}}}}}
        if abandoned { return .infinity }

        let excluded = columns.withUnsafeBufferPointer { columns in
            columnDifference.withUnsafeBufferPointer { Self.worstBand(columns, $0, width: band) }
        }
        let keptColumns = sampledColumns - (excluded.end - excluded.start)
        guard keptColumns > 0 else { return .infinity }
        let channelCount = UInt64(rowCount * keptColumns * 3)
        let difference = totalDifference - excluded.difference
        let edgeExcluded = columnEdgeDifference[excluded.start ..< excluded.end].reduce(0, +)
        let edgeCountExcluded = columnEdgeCount[excluded.start ..< excluded.end].reduce(0, +)
        let edgeChannels = edgeChannelCount - edgeCountExcluded
        let mean = Double(difference) / Double(channelCount)
        let edgeMean = edgeChannels == 0 ? mean : Double(edgeDifference - edgeExcluded) / Double(edgeChannels)
        return max(mean, edgeMean)
    }

    /// The run of sampled columns, at most `width` pixels wide, with the largest difference.
    private static func worstBand(
        _ columns: UnsafeBufferPointer<Int>, _ differences: UnsafeBufferPointer<UInt64>, width: Int
    ) -> (start: Int, end: Int, difference: UInt64) {
        var best = (start: 0, end: 0, difference: UInt64(0))
        guard width > 0 else { return best }
        var start = 0
        var sum: UInt64 = 0
        for end in 0 ..< columns.count {
            sum += differences[end]
            while columns[end] - columns[start] >= width {
                sum -= differences[start]
                start += 1
            }
            if sum > best.difference { best = (start, end + 1, sum) }
        }
        return best
    }

    private static func fixedRows(_ previous: RGBAImage, _ next: RGBAImage) -> (top: Int, bottom: Int) {
        guard previous.height == next.height else { return (0, 0) }
        let rowBytes = previous.width * 4
        // shortcut: detect unchanged edges within a quarter viewport, revisit for larger sticky panels.
        let limit = previous.height / 4
        // A sticky bar may change slightly as content passes under it (a shadow
        // fading in), and the overlay scrollbar thumb moves across it on every
        // frame. Allow both: small changes anywhere, large ones only within one
        // narrow run of columns. A scrolled text row changes sharply across it.
        let band = scrollbarBand(width: previous.width)
        func matches(_ row: Int) -> Bool {
            var first = -1
            for column in 0 ..< previous.width {
                let offset = row * rowBytes + column * 4
                for channel in 0 ..< 3 where abs(Int(previous.pixels[offset + channel]) - Int(next.pixels[offset + channel])) > 40 {
                    if first < 0, band > 0 { first = column } else if first < 0 || column - first >= band { return false }
                    break
                }
            }
            return true
        }
        var top = 0
        while top < limit, matches(top) { top += 1 }
        var bottom = 0
        while bottom < limit, matches(previous.height - bottom - 1) { bottom += 1 }
        // A sticky bar's soft shadow tints whatever content passes under it, so those
        // rows differ in every frame. On smooth content (a gradient, blank space) they
        // can be the only disagreement left; treat them as part of the bar.
        let shadow = min(32, previous.height / 16)
        if top > 0 { top = min(limit, top + shadow) }
        if bottom > 0 { bottom = min(limit, bottom + shadow) }
        return (top, bottom)
    }

    private static func samplePosition(sample: Int, count: Int, extent: Int) -> Int {
        guard count > 1 else { return extent / 2 }
        return sample * (extent - 1) / (count - 1)
    }

    private static let maximumVerifiedCandidates = 4
    /// Columns that may disagree without counting against a match: wider than a
    /// macOS overlay scrollbar thumb at 2x, a small part of a real selection, and
    /// none for tiny frames, where every column matters.
    private static func scrollbarBand(width: Int) -> Int {
        width >= 128 ? min(64, width / 8) : 0
    }

    fileprivate struct RGBAImage {
        let width: Int
        let height: Int
        let pixels: [UInt8]
        /// True where any RGB channel differs by more than 8 from the left or upper neighbour.
        let edges: [Bool]
        /// Rows with a meaningful number of edge pixels, ascending.
        let contentRows: [Int]

        init(width: Int, height: Int, pixels: [UInt8]) {
            self.width = width
            self.height = height
            self.pixels = pixels
            var edges = [Bool](repeating: false, count: width * height)
            var rowEdges = [Int](repeating: 0, count: height)
            pixels.withUnsafeBufferPointer { p in
                edges.withUnsafeMutableBufferPointer { e in
                    for y in 0 ..< height {
                        var count = 0
                        for x in 0 ..< width {
                            let offset = (y * width + x) * 4
                            let left = x > 0 ? offset - 4 : offset
                            let above = y > 0 ? offset - width * 4 : offset
                            for channel in 0 ..< 3 {
                                let value = Int(p[offset + channel])
                                if abs(value - Int(p[left + channel])) > 8 || abs(value - Int(p[above + channel])) > 8 {
                                    e[y * width + x] = true
                                    count += 1
                                    break
                                }
                            }
                        }
                        rowEdges[y] = count
                    }
                }
            }
            self.edges = edges
            let minimumEdges = max(4, width / 200)
            contentRows = (0 ..< height).filter { rowEdges[$0] >= minimumEdges }
        }
    }

    /// The RGB space to stitch `image` in: its own, so drawing it is a plain copy
    /// (a conversion cost several times more) and the result keeps its colors.
    fileprivate static func workingColorSpace(for image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb { return space }
        return CGColorSpaceCreateDeviceRGB()
    }

    fileprivate static func rgbaImage(
        from image: CGImage, frameIndex: Int, colorSpace: CGColorSpace
    ) throws -> RGBAImage {
        let width = image.width
        let height = image.height
        let rowBytes = try rowByteCount(width: width)
        let (byteCount, overflow) = rowBytes.multipliedReportingOverflow(by: height)
        guard !overflow else { throw ScrollStitcherError.outputTooLarge }

        var pixels = [UInt8](repeating: 0, count: byteCount)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: rowBytes,
                space: colorSpace,
                bitmapInfo: rgbaBitmapInfo.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else {
            throw ScrollStitcherError.pixelConversionFailed(frameIndex: frameIndex)
        }
        return RGBAImage(width: width, height: height, pixels: pixels)
    }

    fileprivate static func makeImage(pixels: [UInt8], width: Int, height: Int, colorSpace: CGColorSpace) -> CGImage? {
        let rowBytes = width * 4
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: rgbaBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func rowByteCount(width: Int) throws -> Int {
        let (rowBytes, overflow) = width.multipliedReportingOverflow(by: 4)
        guard !overflow else { throw ScrollStitcherError.outputTooLarge }
        return rowBytes
    }

    private static let rgbaBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
    ).union(.byteOrder32Big)
}

/// Stitches frames one at a time. Each append converts only the new frame and
/// grows one buffer, so a long capture costs O(total) rather than O(total²).
/// Not thread-safe: callers must serialize appends.
public final class ScrollStitchSession: @unchecked Sendable {
    private let stitcher: ScrollStitcher
    private let colorSpace: CGColorSpace
    private var previous: ScrollStitcher.RGBAImage
    private var pixels: [UInt8]
    private var height: Int
    /// Stitched row where `previous` starts. Frames may scroll back over rows
    /// already captured; they then only move this position.
    private var viewportTop = 0
    /// Rows at the stitched image's top and bottom that hold a sticky bar rather
    /// than page content, replaced when the image grows past them.
    private var headerRows = 0
    private var footerRows = 0
    private var lastShift: Int?
    public private(set) var frameCount = 1

    /// Bytes held by the stitched image so far, for callers that cap memory.
    public var byteCount: Int { pixels.count }

    public init(first: CGImage, stitcher: ScrollStitcher = ScrollStitcher()) throws {
        try stitcher.validateConfiguration()
        colorSpace = ScrollStitcher.workingColorSpace(for: first)
        let image = try ScrollStitcher.rgbaImage(from: first, frameIndex: 0, colorSpace: colorSpace)
        self.stitcher = stitcher
        previous = image
        pixels = image.pixels
        height = image.height
    }

    /// Adds the rows `next` reveals above or below what is captured. On error
    /// nothing changes, so the caller can drop the frame and retry against the
    /// last accepted one; scrolling back to it reconnects.
    @discardableResult
    public func append(_ next: CGImage) throws -> ScrollOverlap {
        guard next.width == previous.width else {
            throw ScrollStitcherError.widthMismatch(frameIndex: frameCount, expected: previous.width, actual: next.width)
        }
        guard next.height == previous.height else {
            throw ScrollStitcherError.frameSizeChanged(frameIndex: frameCount)
        }
        // Every frame is drawn into the first frame's space so pixels stay comparable.
        let frame = try ScrollStitcher.rgbaImage(from: next, frameIndex: frameCount, colorSpace: colorSpace)
        let (shift, overlap, fixedRows) = try stitcher.locate(
            previous, frame, frameIndex: frameCount, lastShift: lastShift
        )
        let frameHeight = frame.height
        let rowBytes = frame.width * 4
        let top = viewportTop + shift
        if viewportTop == 0 { headerRows = fixedRows.top }
        if viewportTop + frameHeight == height { footerRows = fixedRows.bottom }

        let (grownHeight, overflow) = height.addingReportingOverflow(max(0, top + frameHeight - height, -top))
        guard !overflow, !grownHeight.multipliedReportingOverflow(by: rowBytes).overflow else {
            throw ScrollStitcherError.outputTooLarge
        }
        if top + frameHeight > height {
            // Replace the old footer with the newly revealed rows and the frame's own footer.
            let cut = max(height - footerRows, top)
            pixels.removeLast((height - cut) * rowBytes)
            pixels.append(contentsOf: frame.pixels[((cut - top) * rowBytes)...])
            height = top + frameHeight
            footerRows = fixedRows.bottom
            viewportTop = top
        } else if top < 0 {
            // Scrolled above the first frame: the same in reverse, before the header.
            let cut = min(headerRows, top + frameHeight)
            pixels.replaceSubrange(0 ..< cut * rowBytes, with: frame.pixels[0 ..< (cut - top) * rowBytes])
            height -= top
            headerRows = fixedRows.top
            viewportTop = 0
        } else {
            viewportTop = top
        }
        lastShift = shift
        previous = frame
        frameCount += 1
        return overlap
    }

    public func makeImage() throws -> CGImage {
        guard let image = ScrollStitcher.makeImage(pixels: pixels, width: previous.width, height: height, colorSpace: colorSpace) else {
            throw ScrollStitcherError.outputCreationFailed
        }
        return image
    }
}
