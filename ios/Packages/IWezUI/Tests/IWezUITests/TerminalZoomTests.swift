import CoreGraphics
import IWezRender
import Testing
@testable import IWezUI

@Suite struct TerminalZoomTests {
    @Test func sizeClassesPickTheDeviceRules() {
        #expect(TerminalDeviceClass(horizontalRegular: false, verticalRegular: true) == .phonePortrait)
        #expect(TerminalDeviceClass(horizontalRegular: false, verticalRegular: false) == .phoneLandscape)
        // A Pro Max iPhone in landscape is regular × compact: still the phone landscape rule.
        #expect(TerminalDeviceClass(horizontalRegular: true, verticalRegular: false) == .phoneLandscape)
        #expect(TerminalDeviceClass(horizontalRegular: true, verticalRegular: true) == .pad)
        #expect(!TerminalDeviceClass.pad.pagesWithContentSwipes)
        #expect(TerminalDeviceClass.phonePortrait.pagesWithContentSwipes)
    }

    @Test func fitWidthFillsTheWidthWithoutOverflowing() {
        for (columns, width) in [(149, 750.0), (299, 1376.0), (80, 402.0)] as [(Int, CGFloat)] {
            let size = TerminalZoom.fitWidthFontSize(columns: columns, width: width, scale: 3)
            let gridWidth = CellMetrics(fontSize: size, scale: 3).contentSize(columns: columns, rows: 1).width
            #expect(gridWidth <= width)
            #expect(gridWidth > width - CGFloat(columns) / 3)
        }
    }

    @Test func iPhonePortraitOpensOneToOne() {
        #expect(TerminalZoom.defaultMode(device: .phonePortrait, columns: 149, width: 402, scale: 3) == .oneToOne)
        #expect(TerminalZoom.defaultMode(device: .phonePortrait, columns: 40, width: 402, scale: 3) == .oneToOne)
    }

    @Test func iPhoneLandscapeFitsWidthOnlyWhenLegible() {
        // ux.md §4: 149 columns in ≈750 pt is ≈8.4 pt; 299 columns is ≈4.2 pt.
        #expect(TerminalZoom.defaultMode(device: .phoneLandscape, columns: 149, width: 750, scale: 3) == .fitWidth)
        #expect(TerminalZoom.defaultMode(device: .phoneLandscape, columns: 299, width: 750, scale: 3) == .oneToOne)
    }

    @Test func iPadFitsWidthDownToSevenPoints() {
        // §7.4: 299 columns full-screen on the 13″ iPad Pro is ≈7.7 pt, beside a sidebar ≈5.9 pt.
        #expect(TerminalZoom.defaultMode(device: .pad, columns: 299, width: 1376, scale: 2) == .fitWidth)
        #expect(TerminalZoom.defaultMode(device: .pad, columns: 299, width: 1056, scale: 2) == .oneToOne)
    }

    @Test func oneToOneIsReadableAndFollowsTheCursor() {
        #expect(TerminalZoom.oneToOneFontSize >= 11)
        let size = TerminalZoom.fontSize(for: .oneToOne, current: 5, columns: 299, width: 402, scale: 3)
        #expect(size == TerminalZoom.oneToOneFontSize)
        #expect(TerminalZoom.followsCursor(.oneToOne))
        #expect(!TerminalZoom.followsCursor(.fitWidth))
        #expect(!TerminalZoom.followsCursor(.pinched))
        #expect(TerminalZoom.fontSize(for: .pinched, current: 9.5, columns: 299, width: 402, scale: 3) == 9.5)
    }

    @Test func doubleTapTogglesFitWidthAndOneToOne() {
        #expect(TerminalZoom.toggled(.fitWidth) == .oneToOne)
        #expect(TerminalZoom.toggled(.oneToOne) == .fitWidth)
        #expect(TerminalZoom.toggled(.pinched) == .fitWidth)
    }

    @Test func pinchStaysWithinTheFontLimits() {
        #expect(TerminalZoom.clampedPinchScale(1.5, fontSize: 12) == 1.5)
        #expect(12 * TerminalZoom.clampedPinchScale(100, fontSize: 12) == TerminalZoom.maximumFontSize)
        #expect(12 * TerminalZoom.clampedPinchScale(0.01, fontSize: 12) == TerminalZoom.minimumFontSize)
    }
}
