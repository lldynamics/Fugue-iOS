import SwiftUI
import XCTest
@testable import iOSBox

final class DuoLayoutTests: XCTestCase {
    func testAutomaticReadingSplitBalancesNarrowWindowsAndPreservesWideBookSpace() {
        for (width, expectedChat) in [(574.0, 280.0), (820, 403), (1080, 533), (1180, 540), (1376, 599.28)] {
            let fraction = ReadingSplitGeometry.bookFraction(width: width, isPad: true, saved: nil)
            let layout = ReadingSplitGeometry.resolve(
                bounds: CGRect(x: 0, y: 0, width: width, height: 720),
                fraction: fraction, showBook: true, showChat: true
            )
            XCTAssertEqual(layout.second.width, expectedChat, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(layout.first.width, layout.second.width)
            XCTAssertEqual(layout.second.minX - layout.first.maxX, 14, accuracy: 0.01)
        }
    }

    func testManualReadingSplitWinsEvenWhenItMatchesTheOldDefault() {
        for width: CGFloat in [820, 1080, 1376] {
            for saved in [0.36, 0.5, 0.56, 0.72] {
                XCTAssertEqual(ReadingSplitGeometry.bookFraction(width: width, isPad: true, saved: saved), saved)
            }
            XCTAssertEqual(ReadingSplitGeometry.bookFraction(width: width, isPad: false, saved: nil), 0.56)
        }
    }

    func testFlatHorizontalArrangementReservesDividerChannelWithoutOverlap() {
        let bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        let primary = CGRect(x: 0, y: 0, width: 532, height: 669)
        let secondary = CGRect(x: 532, y: 0, width: 419, height: 669)

        let resolved = ReadingSplitGeometry.resolve(
            bounds: bounds,
            fraction: 0.56,
            showBook: true,
            showChat: true,
            measuredPrimary: primary,
            measuredSecondary: secondary,
            hasVerticalDivision: false
        )

        XCTAssertEqual(resolved.first.width, 525, accuracy: 0.1)
        XCTAssertEqual(resolved.second.minX, 539, accuracy: 0.1)
        XCTAssertEqual(resolved.second.width, 412, accuracy: 0.1)
        XCTAssertEqual(resolved.second.minX - resolved.first.maxX, 14, accuracy: 0.1)
        XCTAssertFalse(resolved.stacked)
        XCTAssertEqual(resolved.separator, .interactiveHorizontal(x: 532))
    }

    func testHingeLockedHorizontalArrangementDisablesDragHandle() {
        let bounds = CGRect(x: 0, y: 0, width: 951, height: 669)
        let primary = CGRect(x: 0, y: 0, width: 470, height: 669)
        let secondary = CGRect(x: 481, y: 0, width: 470, height: 669)

        let resolved = ReadingSplitGeometry.resolve(
            bounds: bounds,
            fraction: 0.56,
            showBook: true,
            showChat: true,
            measuredPrimary: primary,
            measuredSecondary: secondary,
            hasVerticalDivision: true
        )

        XCTAssertEqual(resolved.first, primary)
        XCTAssertEqual(resolved.second, secondary)
        XCTAssertEqual(resolved.separator, .none)
    }

    func testFlushVerticalArrangementEmitsStaticHorizontalDivider() {
        let bounds = CGRect(x: 0, y: 0, width: 669, height: 951)
        let primary = CGRect(x: 0, y: 0, width: 669, height: 475)
        let secondary = CGRect(x: 0, y: 475, width: 669, height: 476)

        let resolved = ReadingSplitGeometry.resolve(
            bounds: bounds,
            fraction: 0.56,
            showBook: true,
            showChat: true,
            measuredPrimary: primary,
            measuredSecondary: secondary
        )

        XCTAssertEqual(resolved.first, primary)
        XCTAssertEqual(resolved.second, secondary)
        XCTAssertTrue(resolved.stacked)
        XCTAssertEqual(resolved.separator, .staticVertical(y: 475))
    }

    func testShortStackedWorkspaceLeavesRoomForConversation() {
        XCTAssertEqual(ReadingSplitGeometry.preferredBookFraction(height: 960), 0.5)
        XCTAssertEqual(ReadingSplitGeometry.preferredBookFraction(height: 600), 260.0 / 600, accuracy: 0.001)
        XCTAssertEqual(ReadingSplitGeometry.preferredBookFraction(height: 420), 0.36)
    }

    func testStaleNarrowHorizontalFramesFallBackToBalancedColumns() {
        let bounds = CGRect(x: 0, y: 0, width: 669, height: 951)
        let stalePrimary = CGRect(x: 0, y: 0, width: 532, height: 669)
        let staleSecondary = CGRect(x: 532, y: 0, width: 419, height: 669)

        let resolved = ReadingSplitGeometry.resolve(
            bounds: bounds,
            fraction: 0.56,
            showBook: true,
            showChat: true,
            measuredPrimary: stalePrimary,
            measuredSecondary: staleSecondary
        )

        XCTAssertGreaterThanOrEqual(resolved.first.width, 280)
        XCTAssertGreaterThanOrEqual(resolved.second.width, 280)
        XCTAssertEqual(resolved.first.height, bounds.height)
        XCTAssertEqual(resolved.second.height, bounds.height)
    }

    func testKeyboardShorteningDuringVerticalSplitFallsBackToSideBySide() {
        let shortenedBounds = CGRect(x: 0, y: 0, width: 669, height: 520)
        let topHalf = CGRect(x: 0, y: 0, width: 669, height: 470)
        let bottomHalf = CGRect(x: 0, y: 480, width: 669, height: 471)

        let resolved = ReadingSplitGeometry.resolve(
            bounds: shortenedBounds,
            fraction: 0.56,
            showBook: true,
            showChat: true,
            measuredPrimary: topHalf,
            measuredSecondary: bottomHalf
        )

        XCTAssertEqual(resolved.first.height, 520)
        XCTAssertEqual(resolved.second.height, 520)
        XCTAssertGreaterThanOrEqual(resolved.second.width, 280)
    }

    func testRTLFallbackPlacesPrimaryOnTrailingPhysicalRight() {
        let bounds = CGRect(x: 0, y: 0, width: 900, height: 600)
        let resolved = ReadingSplitGeometry.resolve(
            bounds: bounds,
            fraction: 0.56,
            showBook: true,
            showChat: true,
            layoutDirection: .rightToLeft
        )

        XCTAssertGreaterThan(resolved.first.minX, resolved.second.maxX)
        XCTAssertEqual(resolved.first.minX - resolved.second.maxX, 14, accuracy: 0.1)
    }

    func testControlOcclusionAvoidsCornerCameraAndIgnoresCenteredDynamicIsland() {
        let bounds = CGRect(x: 0, y: 0, width: 466, height: 48)

        let leadingCamera = ControlOcclusionRegion(
            frame: CGRect(x: 8, y: 0, width: 28, height: 28),
            margins: EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 8)
        )
        let leadingInsets = ControlOcclusionLayout.horizontalInsets(bounds: bounds, regions: [leadingCamera])
        XCTAssertEqual(leadingInsets.leading, 44, accuracy: 0.1)
        XCTAssertEqual(leadingInsets.trailing, 0, accuracy: 0.1)

        let trailingCamera = ControlOcclusionRegion(
            frame: CGRect(x: 430, y: 0, width: 28, height: 28),
            margins: EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 4)
        )
        let trailingInsets = ControlOcclusionLayout.horizontalInsets(bounds: bounds, regions: [trailingCamera])
        XCTAssertEqual(trailingInsets.leading, 0, accuracy: 0.1)
        XCTAssertEqual(trailingInsets.trailing, 44, accuracy: 0.1)

        let dynamicIsland = ControlOcclusionRegion(
            frame: CGRect(x: 170, y: 0, width: 126, height: 37),
            margins: EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        )
        let islandInsets = ControlOcclusionLayout.horizontalInsets(bounds: bounds, regions: [dynamicIsland])
        XCTAssertEqual(islandInsets.leading, 0, accuracy: 0.1)
        XCTAssertEqual(islandInsets.trailing, 0, accuracy: 0.1)

        let adjacentMarginOnly = ControlOcclusionRegion(
            frame: CGRect(x: -20, y: 0, width: 20, height: 28),
            margins: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 14)
        )
        let marginInsets = ControlOcclusionLayout.horizontalInsets(bounds: bounds, regions: [adjacentMarginOnly])
        XCTAssertEqual(marginInsets.leading, 14, accuracy: 0.1)
    }

    func testPDFSpreadNavigationStepsBySpreadAndDisablesAtFinalPair() {
        let evenSpread0 = NativePDFSpreadNavigation.visibleRange(currentPage: 0, maxPage: 3, showsSpread: true)
        XCTAssertEqual(evenSpread0, 0...1)
        XCTAssertEqual(NativePDFSpreadNavigation.nextPage(visibleRange: evenSpread0, maxPage: 3), 2)

        let evenSpreadLast = NativePDFSpreadNavigation.visibleRange(currentPage: 2, maxPage: 3, showsSpread: true)
        XCTAssertEqual(evenSpreadLast, 2...3)
        XCTAssertEqual(evenSpreadLast.upperBound, 3)
        XCTAssertEqual(NativePDFSpreadNavigation.previousPage(visibleRange: evenSpreadLast, showsSpread: true), 0)

        let oddSpreadLast = NativePDFSpreadNavigation.visibleRange(currentPage: 4, maxPage: 4, showsSpread: true)
        XCTAssertEqual(oddSpreadLast, 4...4)
        XCTAssertEqual(NativePDFSpreadNavigation.previousPage(visibleRange: oddSpreadLast, showsSpread: true), 2)

        let single = NativePDFSpreadNavigation.visibleRange(currentPage: 1, maxPage: 3, showsSpread: false)
        XCTAssertEqual(single, 1...1)
        XCTAssertEqual(NativePDFSpreadNavigation.previousPage(visibleRange: single, showsSpread: false), 0)
        XCTAssertEqual(NativePDFSpreadNavigation.nextPage(visibleRange: single, maxPage: 3), 2)
    }

    func testPhoneInboxLayoutSwitchesToTwoColumnsAndAvoidsHingeCrease() {
        let duoLandscapeFlat = PhoneInboxLayoutMetrics.resolve(containerSize: CGSize(width: 867, height: 669))
        XCTAssertTrue(duoLandscapeFlat.usesTwoColumns)
        XCTAssertTrue(duoLandscapeFlat.isCompactHeight)
        XCTAssertEqual(duoLandscapeFlat.leadingColumnWidth ?? 0, 397.5, accuracy: 0.1)
        XCTAssertEqual(duoLandscapeFlat.trailingColumnWidth ?? 0, 397.5, accuracy: 0.1)
        XCTAssertEqual(duoLandscapeFlat.centerGutter, 32, accuracy: 0.1)

        // Unfolded Duo with vertical crease at x = 475.5 inside an 867pt container.
        let duoLandscapeHinge = PhoneInboxLayoutMetrics.resolve(
            containerSize: CGSize(width: 867, height: 669),
            verticalDivision: CGRect(x: 470, y: 0, width: 11, height: 669)
        )
        XCTAssertTrue(duoLandscapeHinge.usesTwoColumns)
        XCTAssertGreaterThanOrEqual(duoLandscapeHinge.leadingColumnWidth ?? 0, 310)
        XCTAssertGreaterThanOrEqual(duoLandscapeHinge.trailingColumnWidth ?? 0, 310)
        XCTAssertGreaterThanOrEqual(duoLandscapeHinge.centerGutter, 35)

        // Duo portrait (669x951) and folded outer Duo (466x678) stay single-column.
        let duoPortrait = PhoneInboxLayoutMetrics.resolve(containerSize: CGSize(width: 669, height: 951))
        XCTAssertFalse(duoPortrait.usesTwoColumns)
        XCTAssertFalse(duoPortrait.isCompactHeight)

        let duoOuter = PhoneInboxLayoutMetrics.resolve(containerSize: CGSize(width: 466, height: 678))
        XCTAssertFalse(duoOuter.usesTwoColumns)
        XCTAssertTrue(duoOuter.isCompactHeight)

        let standardPhone = PhoneInboxLayoutMetrics.resolve(containerSize: CGSize(width: 402, height: 874))
        XCTAssertFalse(standardPhone.usesTwoColumns)
        XCTAssertFalse(standardPhone.isCompactHeight)
    }

    func testBookReaderLayoutMetricsAdaptsTypographyToSplitPaneWidth() {
        let fullWide = BookReaderLayoutMetrics.resolve(paneWidth: 867, isRegularWidth: true, scaledReadingSize: 25)
        XCTAssertEqual(fullWide.horizontalPadding, 36)
        XCTAssertEqual(fullWide.baseReadingSize, 25)
        XCTAssertFalse(fullWide.usesCompactChapterTitle)

        let duoSplit = BookReaderLayoutMetrics.resolve(paneWidth: 440, isRegularWidth: true, scaledReadingSize: 25)
        XCTAssertEqual(duoSplit.horizontalPadding, 22)
        XCTAssertEqual(duoSplit.baseReadingSize, 21)
        XCTAssertTrue(duoSplit.usesCompactChapterTitle)

        let compactOuter = BookReaderLayoutMetrics.resolve(paneWidth: 380, isRegularWidth: false, scaledReadingSize: 25)
        XCTAssertEqual(compactOuter.horizontalPadding, 20)
        XCTAssertEqual(compactOuter.baseReadingSize, 21)
        XCTAssertTrue(compactOuter.usesCompactChapterTitle)

        let unmeasuredRegular = BookReaderLayoutMetrics.resolve(paneWidth: 0, isRegularWidth: true, scaledReadingSize: 25)
        XCTAssertEqual(unmeasuredRegular.horizontalPadding, 36)
        XCTAssertEqual(unmeasuredRegular.baseReadingSize, 25)
    }
}
