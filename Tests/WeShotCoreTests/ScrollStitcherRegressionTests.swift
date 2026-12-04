import CoreGraphics
import Foundation
import Testing
@testable import WeShotCore

@Suite("Scroll stitcher regressions")
struct ScrollStitcherRegressionTests {
    @Test("Unrelated sparse text cannot match through its white background")
    func unrelatedSparseTextIsRejected() {
        let previous = makeImage(width: 600, height: 400) { x, y in
            let value: UInt8 = (20 ..< 80).contains(x) && (10 ..< 15).contains(y % 50) ? 0 : 255
            return (value, value, value)
        }
        let next = makeImage(width: 600, height: 400) { x, y in
            let value: UInt8 = (200 ..< 260).contains(x) && (10 ..< 15).contains(y % 43) ? 0 : 255
            return (value, value, value)
        }

        do {
            _ = try ScrollStitcher().stitch([previous, next])
            Issue.record("Unrelated text was accepted as an overlap.")
        } catch {
            guard case .overlapNotFound = error as? ScrollStitcherError else {
                Issue.record("Expected rejected alignment, got \(error).")
                return
            }
        }
    }

    @Test("Sparse text retains the correct overlap and every output pixel")
    func sparseTextScrollReconstructsPixels() throws {
        let width = 300
        let height = 200
        let distance = 47
        let pixel = { (x: Int, y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) in
            let line = y / 19
            let value: UInt8 = y % 19 < 3 && (10 ..< 30 + line * 7 % 110).contains(x) ? 0 : 255
            return (value, value, value)
        }
        let previous = makeImage(width: width, height: height, pixel: pixel)
        let next = makeImage(width: width, height: height) { x, y in pixel(x, y + distance) }
        let expected = makeImage(width: width, height: height + distance, pixel: pixel)

        let result = try ScrollStitcher().stitch([previous, next])

        #expect(result.overlaps.map(\.pixels) == [height - distance])
        #expect((result.image.dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
    }

    @Test("Fixed page edges appear only once across an incremental seam")
    func fixedFooterIsRemovedFromTheMiddleOfTheImage() throws {
        let width = 64
        let height = 240
        let distance = 30
        let header = 20
        let footer = 8
        let pixel = { (x: Int, y: Int, offset: Int) -> (red: UInt8, green: UInt8, blue: UInt8) in
            y < header || y >= height - footer
                ? (255, 255, 255)
                : self.patternPixel(x: x, y: y - header + offset)
        }
        let first = makeImage(width: width, height: height) { x, y in pixel(x, y, 0) }
        let second = makeImage(width: width, height: height) { x, y in pixel(x, y, distance) }
        let third = makeImage(width: width, height: height) { x, y in pixel(x, y, distance * 2) }
        let expected = makeImage(width: width, height: height + distance * 2) { x, y in
            y < header || y >= height + distance * 2 - footer
                ? (255, 255, 255)
                : self.patternPixel(x: x, y: y - header)
        }
        let session = try ScrollStitchSession(first: first)
        try session.append(second)
        let incrementalOverlap = try session.append(third)
        let batch = try ScrollStitcher().stitch([first, second, third])

        #expect(batch.overlaps.map(\.pixels) == [height - distance, height - distance])
        #expect(incrementalOverlap.pixels == height - distance)
        #expect((batch.image.dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
        #expect((try session.makeImage().dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
    }

    @Test("Scrolling above the first frame prepends the revealed rows")
    func upwardScrollPrepends() throws {
        let previous = makeImage(width: 60, height: 160) { x, y in
            patternPixel(x: x, y: y + 35)
        }
        let next = makePatternImage(width: 60, height: 160)
        let expected = makePatternImage(width: 60, height: 195)

        let result = try ScrollStitcher().stitch([previous, next])

        #expect((result.image.dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
    }

    @Test("Scrolling back over captured rows adds nothing, and scrolling down again reconnects")
    func scrollBackThenDownReconnects() throws {
        let frames = [0, 40, 80, 50, 20, 70, 120].map { offset in
            makeImage(width: 60, height: 160) { x, y in patternPixel(x: x, y: y + offset) }
        }
        let expected = makePatternImage(width: 60, height: 280)

        let result = try ScrollStitcher().stitch(frames)

        #expect((result.image.dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
    }

    @Test("A moving overlay scrollbar thumb does not break a sticky header or a sparse page")
    func scrollbarThumbIsTolerated() throws {
        // Real WebKit frames failed on the first pair: the thumb moved inside the
        // sticky header, so the header no longer counted as fixed, and on sparse
        // content the thumb was most of the visible edges.
        let width = 800, height = 600, header = 60
        func page(_ x: Int, _ y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
            (y * 7919) % 1013 < 40 && (x + y * 13) % 50 < 30 ? (30, 30, 30) : (255, 255, 255)
        }
        func frame(_ offset: Int) -> CGImage {
            makeImage(width: width, height: height) { x, y in
                let thumb = offset / 4 + 20
                if x >= 780, x < 794, y >= thumb, y < thumb + 100 { return (120, 120, 120) }
                if y < header { return (40, 90, UInt8(140 + x % 40)) }
                return page(x, y + offset)
            }
        }

        let result = try ScrollStitcher().stitch([frame(0), frame(150), frame(300)])

        #expect(result.image.height == height + 300)
    }

    @Test("A changed frame size is reported instead of being stitched")
    func frameSizeChangeIsReported() throws {
        let session = try ScrollStitchSession(first: makePatternImage(width: 60, height: 160))
        #expect(throws: ScrollStitcherError.frameSizeChanged(frameIndex: 1)) {
            try session.append(makePatternImage(width: 60, height: 170))
        }
    }

    @Test("A stationary page with a small brightness change adds no rows")
    func stationaryPageWithSmallChangeAddsNoRows() {
        let previous = makePatternImage(width: 60, height: 160)
        let next = makeImage(width: 60, height: 160) { x, y in
            let color = patternPixel(x: x, y: y)
            return (color.red == 255 ? 254 : color.red + 1,
                    color.green == 255 ? 254 : color.green + 1,
                    color.blue == 255 ? 254 : color.blue + 1)
        }

        do {
            _ = try ScrollStitcher().stitch([previous, next])
            Issue.record("A stationary page added rows.")
        } catch {
            #expect(error as? ScrollStitcherError == .noNewContent(frameIndex: 1))
        }
    }

    @Test("Small pixel noise preserves a genuine scroll displacement")
    func noisyScrollRetainsCorrectOverlap() throws {
        let width = 60
        let height = 160
        let distance = 35
        let previous = makePatternImage(width: width, height: height)
        let next = makeImage(width: width, height: height) { x, y in
            let color = patternPixel(x: x, y: y + distance)
            let noise = (x + y) % 3 - 1
            func noisy(_ value: UInt8) -> UInt8 { UInt8(clamping: Int(value) + noise) }
            return (noisy(color.red), noisy(color.green), noisy(color.blue))
        }

        let result = try ScrollStitcher().stitch([previous, next])

        #expect(result.overlaps.map(\.pixels) == [height - distance])
        #expect(result.image.height == height + distance)
    }

    @Test("Incremental alignment rejects a stationary viewport after the image grows")
    func incrementalStationaryViewportAddsNoRows() throws {
        let width = 60
        let height = 160
        let previous = makePatternImage(width: width, height: height)
        let next = makeImage(width: width, height: height) { x, y in patternPixel(x: x, y: y + 35) }
        let changed = makeImage(width: width, height: height) { x, y in
            let color = patternPixel(x: x, y: y + 35)
            func changed(_ value: UInt8) -> UInt8 { value == 255 ? 254 : value + 1 }
            return (changed(color.red), changed(color.green), changed(color.blue))
        }
        let session = try ScrollStitchSession(first: previous)
        try session.append(next)
        let before = try session.makeImage()

        do {
            try session.append(changed)
            Issue.record("A stationary viewport added rows after the image grew.")
        } catch {
            #expect(error as? ScrollStitcherError == .noNewContent(frameIndex: 2))
        }
        // A rejected frame must leave the session untouched.
        #expect(session.frameCount == 2)
        #expect((try session.makeImage().dataProvider!.data! as Data) == (before.dataProvider!.data! as Data))
    }

    @Test("A one-level pixel change cannot choose between repeated rows")
    func noisyPeriodicContentIsAmbiguous() {
        let previous = makeImage(width: 40, height: 160) { x, y in
            patternPixel(x: x, y: y % 13)
        }
        let next = makeImage(width: 40, height: 160) { x, y in
            let color = patternPixel(x: x, y: (y + 35) % 13)
            let noise = y.isMultiple(of: 3) ? 1 : 0
            func noisy(_ value: UInt8) -> UInt8 { UInt8(clamping: Int(value) + noise) }
            return (noisy(color.red), noisy(color.green), noisy(color.blue))
        }

        do {
            _ = try ScrollStitcher().stitch([previous, next])
            Issue.record("Noise selected an arbitrary repeated row.")
        } catch {
            guard case .ambiguousOverlap = error as? ScrollStitcherError else {
                Issue.record("Expected ambiguous repeated content, got \(error).")
                return
            }
        }
    }

    @Test("Identical solid frames report no new content")
    func identicalSolidFramesReportNoNewContent() {
        let frame = makeImage(width: 9, height: 12) { _, _ in
            (red: 42, green: 99, blue: 173)
        }

        expectNoNewContent(for: frame)
    }

    @Test("Identical periodic frames report no new content")
    func identicalPeriodicFramesReportNoNewContent() {
        let frame = makeImage(width: 9, height: 12) { x, y in
            let phase = y % 3
            return (
                red: UInt8(phase * 80 + x),
                green: UInt8(phase * 40 + x * 2),
                blue: UInt8(phase * 20 + x * 3)
            )
        }

        expectNoNewContent(for: frame)
    }

    @Test("An unsampled changed column cannot masquerade as full overlap")
    func changedUnsampledColumnIsVerifiedAcrossAllPixels() {
        let width = 9
        let height = 12
        let previous = makePatternImage(width: width, height: height)
        let next = makeImage(width: width, height: height) { x, y in
            if x == width / 2 {
                return (red: 255, green: 255, blue: 255)
            }
            return patternPixel(x: x, y: y)
        }
        let stitcher = ScrollStitcher(
            configuration: .init(
                minimumOverlapPixels: 3,
                maximumOverlapFraction: 1,
                maximumMeanAbsoluteError: 1,
                sampledRowsPerCandidate: height,
                sampledColumns: 2
            )
        )

        expectOverlapNotFound(for: [previous, next], using: stitcher)
    }

    @Test("An unsampled changed row cannot masquerade as full overlap")
    func changedUnsampledRowIsVerifiedAcrossAllPixels() {
        let width = 9
        let height = 12
        let previous = makePatternImage(width: width, height: height)
        let next = makeImage(width: width, height: height) { x, y in
            if y == height / 2 {
                return (red: 255, green: 255, blue: 255)
            }
            return patternPixel(x: x, y: y)
        }
        let stitcher = ScrollStitcher(
            configuration: .init(
                minimumOverlapPixels: 3,
                maximumOverlapFraction: 1,
                maximumMeanAbsoluteError: 1,
                sampledRowsPerCandidate: 2,
                sampledColumns: width
            )
        )

        expectOverlapNotFound(for: [previous, next], using: stitcher)
    }

    @Test("Default tolerance accepts a fixed browser toolbar")
    func defaultToleranceAcceptsFixedBrowserToolbar() throws {
        let width = 32
        let height = 120
        let toolbarHeight = 20
        let scrollDistance = 30
        let frame = { (offset: Int) in
            makeImage(width: width, height: height) { x, y in
                y < toolbarHeight
                    ? (red: 255, green: 255, blue: 255)
                    : self.patternPixel(x: x, y: y - toolbarHeight + offset)
            }
        }

        let result = try ScrollStitcher().stitch([frame(0), frame(scrollDistance)])

        #expect(result.overlaps.map(\.pixels) == [height - scrollDistance])
        #expect(result.overlaps[0].meanAbsoluteError <= 8)
        #expect(result.image.height == height + scrollDistance)
    }

    private func expectNoNewContent(for frame: CGImage) {
        let stitcher = ScrollStitcher(
            configuration: .init(
                minimumOverlapPixels: 3,
                maximumOverlapFraction: 1,
                maximumMeanAbsoluteError: 0,
                sampledRowsPerCandidate: 4,
                sampledColumns: 4
            )
        )

        do {
            _ = try stitcher.stitch([frame, frame])
            Issue.record("Expected noNewContent, but stitching succeeded.")
        } catch {
            #expect(error as? ScrollStitcherError == .noNewContent(frameIndex: 1))
        }
    }

    private func expectOverlapNotFound(
        for frames: [CGImage],
        using stitcher: ScrollStitcher
    ) {
        do {
            _ = try stitcher.stitch(frames)
            Issue.record("Expected overlapNotFound, but stitching succeeded.")
        } catch {
            guard case let .overlapNotFound(frameIndex, bestError, allowedError) =
                error as? ScrollStitcherError
            else {
                Issue.record("Expected overlapNotFound, got \(error).")
                return
            }
            #expect(frameIndex == 1)
            #expect(bestError > allowedError)
            #expect(allowedError == 1)
        }
    }

    @Test("A sliver that happens to match does not veto a full-height overlap")
    func sliverMatchIsNotAmbiguity() throws {
        let width = 64, height = 200, distance = 40
        // Page rows 184..<200 repeat rows 40..<56, so a 16-row overlap matches exactly
        // alongside the true 160-row one (seen on real text pages at 1600x1400).
        func page(_ x: Int, _ y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
            patternPixel(x: x, y: (184 ..< 200).contains(y) ? y - 144 : y)
        }
        let previous = makeImage(width: width, height: height) { x, y in page(x, y) }
        let next = makeImage(width: width, height: height) { x, y in page(x, y + distance) }
        let expected = makeImage(width: width, height: height + distance) { x, y in page(x, y) }

        let result = try ScrollStitcher().stitch([previous, next])

        #expect(result.overlaps.map(\.pixels) == [height - distance])
        #expect((result.image.dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
    }

    @Test("Variable-speed scrolling stitches exactly through the predicted-overlap search")
    func variableSpeedMatchesGroundTruth() throws {
        let width = 64, height = 200
        // Speeding up, slowing down and stopping exercise window hits, window-edge
        // fallbacks to the full search, and duplicate frames.
        let steps = [8, 30, 70, 120, 150, 90, 20, 3, 0, 60]
        var offsets = [0]
        for step in steps { offsets.append(offsets.last! + step) }
        // patternPixel repeats every 256 rows; this page is taller, so use a hash instead.
        func page(_ x: Int, _ y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
            let hash = (x &* 73_856_093) ^ (y &* 19_349_663)
            return (UInt8(truncatingIfNeeded: hash >> 3), UInt8(truncatingIfNeeded: hash >> 11), UInt8(truncatingIfNeeded: hash >> 19))
        }
        let frames = offsets.map { offset in
            makeImage(width: width, height: height) { x, y in page(x, y + offset) }
        }
        let expected = makeImage(width: width, height: height + offsets.last!) { x, y in page(x, y) }

        let session = try ScrollStitchSession(first: frames[0])
        for frame in frames.dropFirst() {
            do {
                try session.append(frame)
            } catch ScrollStitcherError.noNewContent {
                continue // the paused frame
            }
        }

        #expect((try session.makeImage().dataProvider!.data! as Data) == (expected.dataProvider!.data! as Data))
    }

    private func makePatternImage(width: Int, height: Int) -> CGImage {
        makeImage(width: width, height: height, pixel: patternPixel)
    }

    private func patternPixel(x: Int, y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
        (
            red: UInt8((y * 11 + x) & 0xff),
            green: UInt8((y * 13 + x * 2) & 0xff),
            blue: UInt8((y * 17 + x * 3) & 0xff)
        )
    }

    private func makeImage(
        width: Int,
        height: Int,
        pixel: (Int, Int) -> (red: UInt8, green: UInt8, blue: UInt8)
    ) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let color = pixel(x, y)
                let offset = (y * width + x) * 4
                pixels[offset] = color.red
                pixels[offset + 1] = color.green
                pixels[offset + 2] = color.blue
            }
        }

        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
        ).union(.byteOrder32Big)
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }
}
