import XCTest
@testable import PlayBoxPlus

/// Pure VideoTrimLogic: range clamping, time formatting,
/// output naming and the export-format fallback order.
/// The AVAssetExportSession path itself needs a real video
/// file and is exercised on device / simulator, not here.
final class VideoTrimTests: XCTestCase {

    // MARK: Trimmable extensions

    func testTrimmableExtensions() {
        XCTAssertTrue(VideoTrimLogic.isTrimmable(
            fileExtension: "mp4"))
        XCTAssertTrue(VideoTrimLogic.isTrimmable(
            fileExtension: "MOV"))
        XCTAssertTrue(VideoTrimLogic.isTrimmable(
            fileName: "clip.m4v"))
        XCTAssertFalse(VideoTrimLogic.isTrimmable(
            fileExtension: "mkv"))
        XCTAssertFalse(VideoTrimLogic.isTrimmable(
            fileName: "song.mp3"))
        XCTAssertFalse(VideoTrimLogic.isTrimmable(
            fileExtension: ""))
    }

    // MARK: Range clamping

    func testClampedRangeKeepsValidRange() {
        let range = VideoTrimLogic.clampedRange(
            start: 2, end: 8, duration: 10)
        XCTAssertEqual(range.start, 2)
        XCTAssertEqual(range.end, 8)
    }

    func testClampedRangeClampsToBounds() {
        let range = VideoTrimLogic.clampedRange(
            start: -5, end: 99, duration: 10)
        XCTAssertEqual(range.start, 0)
        XCTAssertEqual(range.end, 10)
    }

    func testClampedRangeSwapsInvertedRange() {
        let range = VideoTrimLogic.clampedRange(
            start: 8, end: 2, duration: 10)
        XCTAssertEqual(range.start, 2)
        XCTAssertEqual(range.end, 8)
    }

    func testClampedRangeEnforcesMinimumDuration() {
        // Too-short selection expands the end first…
        var range = VideoTrimLogic.clampedRange(
            start: 5, end: 5.1, duration: 10)
        XCTAssertEqual(range.start, 5)
        XCTAssertEqual(range.end, 5.5, accuracy: 0.0001)
        // …and pulls the start back at the tail.
        range = VideoTrimLogic.clampedRange(
            start: 9.9, end: 10, duration: 10)
        XCTAssertEqual(range.start, 9.5, accuracy: 0.0001)
        XCTAssertEqual(range.end, 10)
    }

    func testClampedRangeShorterThanMinimum() {
        let range = VideoTrimLogic.clampedRange(
            start: 0.1, end: 0.2, duration: 0.3)
        XCTAssertEqual(range.start, 0)
        XCTAssertEqual(range.end, 0.3, accuracy: 0.0001)
    }

    func testClampedRangeRejectsBadDuration() {
        for duration in [0.0, -1, Double.nan, Double.infinity] {
            let range = VideoTrimLogic.clampedRange(
                start: 1, end: 2, duration: duration)
            XCTAssertEqual(range.start, 0)
            XCTAssertEqual(range.end, 0)
        }
    }

    func testClampedRangeNonFiniteBoundsFallBack() {
        let range = VideoTrimLogic.clampedRange(
            start: .nan, end: .infinity, duration: 10)
        XCTAssertEqual(range.start, 0)
        XCTAssertEqual(range.end, 10)
    }

    func testAdjustedSlidersRespectMinimum() {
        XCTAssertEqual(
            VideoTrimLogic.adjustedStart(
                9.9, end: 10, duration: 10),
            9.5, accuracy: 0.0001)
        XCTAssertEqual(
            VideoTrimLogic.adjustedStart(
                -3, end: 10, duration: 10),
            0)
        XCTAssertEqual(
            VideoTrimLogic.adjustedEnd(
                0.1, start: 0, duration: 10),
            0.5, accuracy: 0.0001)
        XCTAssertEqual(
            VideoTrimLogic.adjustedEnd(
                99, start: 0, duration: 10),
            10)
    }

    // MARK: Time formatting

    func testFormatTime() {
        XCTAssertEqual(VideoTrimLogic.formatTime(0), "0:00.0")
        XCTAssertEqual(VideoTrimLogic.formatTime(5.26), "0:05.3")
        XCTAssertEqual(VideoTrimLogic.formatTime(65.24), "1:05.2")
        XCTAssertEqual(
            VideoTrimLogic.formatTime(3661.5), "1:01:01.5")
        XCTAssertEqual(VideoTrimLogic.formatTime(-2), "0:00.0")
        XCTAssertEqual(VideoTrimLogic.formatTime(.nan), "0:00.0")
        XCTAssertEqual(
            VideoTrimLogic.formatTime(.infinity), "0:00.0")
    }

    // MARK: Output naming

    func testOutputBaseName() {
        XCTAssertEqual(
            VideoTrimLogic.outputBaseName(
                sourceFileName: "旅行.mp4", start: 1.2, end: 5.8),
            "旅行-trim-1.2s-5.8s")
        XCTAssertEqual(
            VideoTrimLogic.outputBaseName(
                sourceFileName: "a/b:c.mov", start: 0, end: 3),
            "a_b_c-trim-0.0s-3.0s")
        XCTAssertEqual(
            VideoTrimLogic.outputBaseName(
                sourceFileName: ".hidden.mp4", start: 0, end: 1),
            "hidden-trim-0.0s-1.0s")
        XCTAssertEqual(
            VideoTrimLogic.outputBaseName(
                sourceFileName: "", start: 0, end: 1),
            "video-trim-0.0s-1.0s")
    }

    func testUniqueFileName() {
        XCTAssertEqual(
            VideoTrimLogic.uniqueFileName(
                base: "a-trim", fileExtension: "mp4",
                existingNames: []),
            "a-trim.mp4")
        XCTAssertEqual(
            VideoTrimLogic.uniqueFileName(
                base: "a-trim", fileExtension: "mp4",
                existingNames: ["a-trim.mp4"]),
            "a-trim-2.mp4")
        // Case-insensitive, and skips taken suffixes.
        XCTAssertEqual(
            VideoTrimLogic.uniqueFileName(
                base: "a-trim", fileExtension: "mp4",
                existingNames: ["A-TRIM.MP4", "a-trim-2.mp4"]),
            "a-trim-3.mp4")
    }

    // MARK: Export format strategy

    func testExportPlansMovStaysMovFirst() {
        XCTAssertEqual(
            VideoTrimLogic.exportPlans(sourceExtension: "mov"),
            [
                .init(preset: .passthrough,
                      fileExtension: "mov"),
                .init(preset: .highestQuality,
                      fileExtension: "mov"),
                .init(preset: .highestQuality,
                      fileExtension: "mp4"),
            ])
    }

    func testExportPlansMp4AndM4vBecomeMp4() {
        for ext in ["mp4", "M4V"] {
            XCTAssertEqual(
                VideoTrimLogic.exportPlans(sourceExtension: ext),
                [
                    .init(preset: .passthrough,
                          fileExtension: "mp4"),
                    .init(preset: .highestQuality,
                          fileExtension: "mp4"),
                    .init(preset: .highestQuality,
                          fileExtension: "mov"),
                ], ext)
        }
    }

    func testSegmentsTotalAndConcatName() {
        let segments = [
            VideoTrimLogic.Segment(start: 1, end: 4),
            VideoTrimLogic.Segment(start: 10, end: 12.5),
        ]
        XCTAssertEqual(
            VideoTrimLogic.segmentsTotal(segments), 5.5)
        XCTAssertEqual(
            VideoTrimLogic.outputBaseName(
                sourceFileName: "clip.mp4",
                segments: segments),
            "clip-拼接2段")
    }

    func testClampedProgress() {
        XCTAssertEqual(VideoTrimLogic.clampedProgress(-0.5), 0)
        XCTAssertEqual(VideoTrimLogic.clampedProgress(0.42), 0.42)
        XCTAssertEqual(VideoTrimLogic.clampedProgress(2), 1)
        XCTAssertEqual(VideoTrimLogic.clampedProgress(.nan), 0)
    }
}
