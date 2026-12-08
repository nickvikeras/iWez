import CoreGraphics
import Foundation
import ImageIO
import IWezInput
import IWezModel
import IWezRender
import Synchronization
import Testing
@testable import IWezUI

// MARK: Content gestures (DESIGN §7.3)

@Suite struct ContentGestureDecisionTests {
    private static let off = ContentGestureSettings()
    private static let tabSwipe = ContentGestureSettings(twoFingerTabSwipe: true)
    private static let overview = ContentGestureSettings(pinchToOverview: true)

    private func decision(
        _ device: TerminalDeviceClass = .phoneLandscape, zoomed: Bool = false, armed: Bool = false,
        grabbed: Bool = false, settings: ContentGestureSettings = off
    ) -> ContentGestureDecision {
        ContentGestureDecision(
            device: device, canPanHorizontally: zoomed, inputArmed: armed, mouseGrabbed: grabbed, settings: settings)
    }

    @Test func oneFingerVerticalScrollsLocallyUnlessArmedAndGrabbed() {
        for settings in [Self.off, ContentGestureSettings(twoFingerTabSwipe: true, pinchToOverview: true)] {
            #expect(decision(settings: settings).oneFingerDrag(axis: .vertical) == .scroll)
            #expect(decision(armed: true, settings: settings).oneFingerDrag(axis: .vertical) == .scroll)
            #expect(decision(grabbed: true, settings: settings).oneFingerDrag(axis: .vertical) == .scroll)
            #expect(decision(armed: true, grabbed: true, settings: settings).oneFingerDrag(axis: .vertical) == .wheel)
            #expect(decision(.pad, armed: true, grabbed: true, settings: settings).oneFingerDrag(axis: .vertical) == .wheel)
        }
    }

    @Test func mouseGrabbedComesFromTheModeBit() {
        #expect(ContentGestureDecision.mouseGrabbed(modeBits: PaneFrame.modeMouseGrabbed))
        #expect(ContentGestureDecision.mouseGrabbed(modeBits: PaneFrame.modeMouseGrabbed | PaneFrame.modeReverseVideo))
        #expect(!ContentGestureDecision.mouseGrabbed(modeBits: PaneFrame.modeReverseVideo))
        #expect(!ContentGestureDecision.mouseGrabbed(modeBits: 0))
    }

    @Test func oneFingerHorizontalPansWhenZoomedAndPagesPanesOnlyInFitWidthOffIPad() {
        #expect(decision(zoomed: true).oneFingerDrag(axis: .horizontal) == .pan)
        #expect(decision(.phonePortrait).oneFingerDrag(axis: .horizontal) == .page)
        #expect(decision(.phoneLandscape).oneFingerDrag(axis: .horizontal) == .page)
        #expect(decision(.pad).oneFingerDrag(axis: .horizontal) == .none)
        #expect(decision(.pad, zoomed: true).oneFingerDrag(axis: .horizontal) == .pan)
        // The tab-swipe switch changes nothing for one finger.
        #expect(decision(settings: Self.tabSwipe).oneFingerDrag(axis: .horizontal) == .page)
    }

    @Test func aOneFingerPageFollowsThePagingRule() {
        let fitWidth = decision()
        let fastLeft = fitWidth.release(
            .page, translation: CGPoint(x: -60, y: 5), velocity: CGPoint(x: -900, y: 0), width: 400)
        #expect(fastLeft == .page(.next))
        let slowShort = fitWidth.release(
            .page, translation: CGPoint(x: 60, y: 0), velocity: CGPoint(x: 100, y: 0), width: 400)
        #expect(slowShort == .none)
        let held = fitWidth.release(
            .page, translation: CGPoint(x: -300, y: 0), velocity: CGPoint(x: -900, y: 0), width: 400,
            heldBeforeMoving: 0.5)
        #expect(held == .none)
    }

    @Test func twoFingersStayAFreePanWithTheSwitchOff() {
        for device in [TerminalDeviceClass.phonePortrait, .phoneLandscape, .pad] {
            for zoomed in [false, true] {
                let off = decision(device, zoomed: zoomed)
                #expect(!off.twoFingerDragNeedsAxis(pinching: false))
                #expect(off.twoFingerDrag(axis: .horizontal, pinching: false) == .freePan)
                #expect(off.twoFingerDrag(axis: nil, pinching: false) == .freePan)
            }
        }
        let release = decision().release(
            .freePan, translation: CGPoint(x: -300, y: 0), velocity: CGPoint(x: -900, y: 40), width: 400)
        #expect(release == .momentum(CGPoint(x: -900, y: 40)))
    }

    @Test func twoFingerHorizontalPagesTabsInFitWidthButPansWhenZoomed() {
        let fitWidth = decision(settings: Self.tabSwipe)
        #expect(fitWidth.twoFingerDragNeedsAxis(pinching: false))
        #expect(fitWidth.twoFingerDrag(axis: .horizontal, pinching: false) == .tabPage)

        let zoomed = decision(zoomed: true, settings: Self.tabSwipe)
        #expect(!zoomed.twoFingerDragNeedsAxis(pinching: false))
        #expect(zoomed.twoFingerDrag(axis: .horizontal, pinching: false) == .freePan)
    }

    @Test func twoFingerVerticalNeverPagesTabs() {
        let fitWidth = decision(settings: Self.tabSwipe)
        #expect(fitWidth.twoFingerDrag(axis: .vertical, pinching: false) == .freePan)
        let release = fitWidth.release(
            .freePan, translation: CGPoint(x: -20, y: -300), velocity: CGPoint(x: -100, y: -1200), width: 400)
        #expect(release == .momentum(CGPoint(x: -100, y: -1200)))
    }

    @Test func iPadHasNoTabSwipeAndAPinchKeepsTwoFingersAPan() {
        let pad = decision(.pad, settings: Self.tabSwipe)
        #expect(!pad.twoFingerDragNeedsAxis(pinching: false))
        #expect(pad.twoFingerDrag(axis: .horizontal, pinching: false) == .freePan)

        let phone = decision(settings: Self.tabSwipe)
        #expect(!phone.twoFingerDragNeedsAxis(pinching: true))
        #expect(phone.twoFingerDrag(axis: .horizontal, pinching: true) == .freePan)
    }

    @Test func aTabSwipePagesFastOrFarAndNeverAfterAPinch() {
        let fitWidth = decision(settings: Self.tabSwipe)
        let fast = fitWidth.release(
            .tabPage, translation: CGPoint(x: -50, y: 4), velocity: CGPoint(x: -500, y: 0), width: 400)
        #expect(fast == .tabPage(.next))
        let far = fitWidth.release(
            .tabPage, translation: CGPoint(x: 150, y: 0), velocity: CGPoint(x: 50, y: 0), width: 400)
        #expect(far == .tabPage(.previous))
        let short = fitWidth.release(
            .tabPage, translation: CGPoint(x: 120, y: 0), velocity: CGPoint(x: 300, y: 0), width: 400)
        #expect(short == .none)
        let pinched = fitWidth.release(
            .tabPage, translation: CGPoint(x: -300, y: 0), velocity: CGPoint(x: -900, y: 0), width: 400, pinched: true)
        #expect(pinched == .none)
    }

    @Test func aTwoFingerDragLocksItsAxisAfterTenPoints() {
        #expect(ContentGestureDecision.lockedAxis(translation: CGPoint(x: 6, y: 6)) == nil)
        #expect(ContentGestureDecision.lockedAxis(translation: CGPoint(x: -12, y: 3)) == .horizontal)
        #expect(ContentGestureDecision.lockedAxis(translation: CGPoint(x: 3, y: 12)) == .vertical)
    }

    @Test func wheelDragsHaveNoMomentum() {
        let release = decision(armed: true, grabbed: true).release(
            .wheel, translation: .zero, velocity: CGPoint(x: 0, y: -3000), width: 400)
        #expect(release == .none)
    }

    @Test func pinchingWellBelowFitWidthOpensTheOverviewOnlyWithTheSwitch() {
        let fit: CGFloat = 8
        #expect(decision().pinchRelease(requestedFontSize: 2, fitWidthFontSize: fit) == .zoom)
        let on = decision(settings: Self.overview)
        #expect(on.pinchRelease(requestedFontSize: 6.3, fitWidthFontSize: fit) == .overview)
        #expect(on.pinchRelease(requestedFontSize: 6.4, fitWidthFontSize: fit) == .zoom)
        #expect(on.pinchRelease(requestedFontSize: 7, fitWidthFontSize: fit) == .zoom)
        #expect(on.pinchRelease(requestedFontSize: 20, fitWidthFontSize: fit) == .zoom)
        #expect(decision(.pad, settings: Self.overview).pinchRelease(requestedFontSize: 3, fitWidthFontSize: fit) == .overview)
    }
}

// MARK: Wheel notches (§7.3, §4.3)

@Suite struct WheelNotchesTests {
    @Test func aFingerMovingUpTurnsTheWheelDownOneNotchPerCellHeight() {
        var notches = WheelNotches()
        let first = notches.add(travel: -45, cellHeight: 18)
        let belowANotch = notches.add(travel: -8, cellHeight: 18)
        let second = notches.add(travel: -1, cellHeight: 18)
        #expect(first?.direction == .down)
        #expect(first?.count == 2)
        #expect(belowANotch == nil)
        #expect(second?.direction == .down)
        #expect(second?.count == 1)
    }

    @Test func aFingerMovingDownTurnsTheWheelUpAndAReversalUsesUpTheCarriedTravel() {
        var notches = WheelNotches()
        let down = notches.add(travel: 10, cellHeight: 18)
        let back = notches.add(travel: -20, cellHeight: 18)
        let up = notches.add(travel: 28, cellHeight: 18)
        #expect(down == nil)
        #expect(back == nil)
        #expect(up?.direction == .up)
        #expect(up?.count == 1)
    }

    @Test func theCellIsTheTouchedCellOfTheLiveViewportClamped() {
        let inside = WheelNotches.liveCell(stableRow: 105, column: 7, liveTop: 100, columns: 80, rows: 24)
        #expect(inside.column == 7 && inside.row == 5)
        let scrolledBack = WheelNotches.liveCell(stableRow: 90, column: -3, liveTop: 100, columns: 80, rows: 24)
        #expect(scrolledBack.column == 0 && scrolledBack.row == 0)
        let past = WheelNotches.liveCell(stableRow: 200, column: 95, liveTop: 100, columns: 80, rows: 24)
        #expect(past.column == 79 && past.row == 23)
    }

    @Test func notchesBecomeOneWheelItemEachAtTheCell() {
        let items = WheelNotches.items(.down, count: 3, at: (column: 4, row: 9))
        #expect(items == Array(repeating: InputItem.wheel(.down, column: 4, row: 9, modifiers: []), count: 3))
    }
}

// MARK: Image paste text (§10.5)

@Suite struct ImagePasteTextTests {
    @Test func theFileNameIsTheUTCTimeAndFourHexDigitsWithTheFormatsExtension() {
        let date = Date(timeIntervalSince1970: 1_790_547_303)  // 2026-09-27 22:15:03 UTC
        #expect(ImagePasteText.fileName(format: .png, date: date, suffix: 0x0a3f) == "iwez-paste-20260927-221503-0a3f.png")
        #expect(ImagePasteText.fileName(format: .jpeg, date: date, suffix: 0xffff) == "iwez-paste-20260927-221503-ffff.jpg")
    }

    @Test func pasteboardBytesAreKeptInTheFirstKeptFormatElseEncodedHEICAsJPEGAndTheRestAsPNG() {
        let png = Data([1]), jpeg = Data([2]), heic = Data([3]), tiff = Data([4]), encoded = Data([9])
        let bytes = ["public.png": png, "public.jpeg": jpeg, "public.heic": heic, "public.tiff": tiff]
        let read = { (_: Int, type: String) in bytes[type] }
        #expect(PasteboardImage.choose(itemTypes: [["public.tiff", "public.jpeg", "public.png"]], data: read)
            == .kept(PastedImage(data: jpeg, format: .jpeg)))
        let photo = PasteboardImage.choose(itemTypes: [["public.heic"]], data: read)
        #expect(photo == .toEncode(heic, as: .jpeg))
        #expect(photo?.pastedImage { $1 == .jpeg ? encoded : nil } == PastedImage(data: encoded, format: .jpeg))
        #expect(PasteboardImage.choose(itemTypes: [["public.heic", "public.png"]], data: read)
            == .kept(PastedImage(data: png, format: .png)))
        let other = PasteboardImage.choose(itemTypes: [["public.tiff"]], data: read)
        #expect(other == .toEncode(tiff, as: .png))
        #expect(other?.pastedImage { data, _ in data == tiff ? encoded : nil } == PastedImage(data: encoded, format: .png))
        #expect(other?.pastedImage { _, _ in nil } == nil)
    }

    /// A rotated photo (EXIF orientation 6: stored landscape, shown portrait) uploads upright, as
    /// a JPEG whose pixels are already turned.
    @Test func encodingAppliesTheOrientationToThePixels() throws {
        let context = try #require(CGContext(
            data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
        let stored = try #require(context.makeImage())
        let tiff = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(tiff, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, stored, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))

        let jpeg = try #require(PasteboardImage.encode(tiff as Data, as: .jpeg))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 2)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 4)
        #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    @Test func onlyImageTypesAreReadBestFirstAndItemsWithoutImageBytesAreSkipped() {
        let jpeg = Data([2])
        var reads: [String] = []
        let chosen = PasteboardImage.choose(
            itemTypes: [["public.utf8-plain-text"], ["public.png", "com.compuserve.gif"], ["public.jpeg", "public.png"]]
        ) { item, type in
            reads.append("\(item):\(type)")
            // The second item's PNG and GIF come back empty.
            return item == 2 && type == "public.jpeg" ? jpeg : Data()
        }
        #expect(chosen == .kept(PastedImage(data: jpeg, format: .jpeg)))
        #expect(reads == ["1:public.png", "1:com.compuserve.gif", "2:public.jpeg"])
        #expect(PasteboardImage.choose(itemTypes: [["public.utf8-plain-text"]]) { _, _ in Data([1]) } == nil)
    }

    @Test func thePathIsQuotedOnlyWhenAShellWouldSplitOrExpandIt() {
        #expect(ImagePasteText.typedPath("/tmp/iwez/iwez-paste-20260927-221503-0a3f.png") == "/tmp/iwez/iwez-paste-20260927-221503-0a3f.png")
        #expect(ImagePasteText.typedPath("/Users/alice/My Shots/a.png") == "'/Users/alice/My Shots/a.png'")
        #expect(ImagePasteText.typedPath("/srv/$HOME/a.png") == "'/srv/$HOME/a.png'")
        #expect(ImagePasteText.typedPath("/srv/it's/a.png") == #"'/srv/it'\''s/a.png'"#)
    }
}

// MARK: Image paste and saved commands through the screen's input (§10.5, §7.11)

/// Records input calls and uploads; `uploadOutcome` answers every upload.
private final class PasteTestCore: HostCore {
    struct Upload: Equatable {
        let bytes: Data
        let fileName: String
        let directory: String
    }

    private let calls = Mutex<[String]>([])
    private let uploadList = Mutex<[Upload]>([])
    private let outcome: Mutex<UploadOutcome>
    private let refusing = Mutex(false)

    init(outcome: UploadOutcome) {
        self.outcome = Mutex(outcome)
    }

    var log: [String] { calls.withLock { $0 } }
    var uploads: [Upload] { uploadList.withLock { $0 } }
    func setOutcome(_ value: UploadOutcome) { outcome.withLock { $0 = value } }
    /// The core refuses every send from now on, as it does once its session ended.
    func refuseInput() { refusing.withLock { $0 = true } }
    private func record(_ call: String) { calls.withLock { $0.append(call) } }

    func connect() {}
    func resume() {}
    func networkChanged() {}
    func disconnect() {}
    func markSeen(pane: UInt64) {}
    func requestImage(pane: UInt64, id: UInt64) {}
    func armInput(pane: UInt64, reason: String) { record("arm \(pane)") }
    func disarmInput(pane: UInt64, reason: String) { record("disarm \(pane)") }
    func disarmAllInput(reason: String) { record("disarm all") }
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome {
        uploadList.withLock { $0.append(Upload(bytes: data, fileName: fileName, directory: directory)) }
        return outcome.withLock { $0 }
    }
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle { NoLoopbackForward() }
    func listPlaces(program: String) async -> PlacesOutcome { .failed(message: "test") }
    func send(_ item: InputItem, pane: UInt64) -> Bool {
        guard !refusing.withLock({ $0 }) else { return false }
        record("send \(pane) \(item)")
        return true
    }
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool {
        guard !refusing.withLock({ $0 }) else { return false }
        record("sendOnce \(pane) \(items)")
        return true
    }
    func perform(_ action: PaneAction) -> UInt64 { 0 }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle { Subscription() }

    final class Subscription: PaneSubscriptionHandle {
        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) {}
        func cancel() {}
    }
}

private final class PasteTestFactory: HostCoreFactory {
    let core = PasteTestCore(outcome: .uploaded(path: "/tmp/iwez/unused.png"))

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore { core }
    func testConnection(config: HostConnectionConfig) async -> TestResult { .failed(stage: "test", reason: "n/a") }
}

/// One live host with pane 1 on screen.
@MainActor
private final class PasteHarness {
    let stores = IWezStores()
    let factory = PasteTestFactory()
    let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000C3")!
    let actor: HostActor
    let input: TerminalInputController
    var pane: PaneRef { PaneRef(host: host, pane: 1) }
    var core: PasteTestCore { factory.core }

    init() async {
        let record = HostRecord(id: host, alias: "devhost", sshHost: "devhost", user: "alice", socketPath: "/tmp/sock")
        stores.sync(records: [record])
        actor = HostActor(record: record, factory: factory, stores: stores)
        await actor.start()
        actor.sink.yield(.state(.live(weztermVersion: "test", codec: 45, via: "ssh", transport: "streamlocal", connectMs: 1)))
        let deadline = ContinuousClock.now + .seconds(3)
        while !stores.hosts.isLive(host), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let actor = actor
        input = TerminalInputController(stores: stores, hostActor: { _ in actor })
        input.setSceneForeground(true)
        input.show(pane: PaneRef(host: host, pane: 1))
    }

    func imagePaste(directory: String) -> ImagePasteController {
        let paste = ImagePasteController(
            input: input, now: { Date(timeIntervalSince1970: 1_790_547_303) }, fileSuffix: { 0xbeef })
        paste.uploadDirectory = { _ in directory }
        return paste
    }

    /// Another window's input on the same host, with `pane` on screen and the accessory bar
    /// docked, so it holds the pane's input lock (§7.7).
    func otherWindowTyping(into pane: PaneRef) -> TerminalInputController {
        let actor = actor
        let other = TerminalInputController(stores: stores, hostActor: { _ in actor })
        other.setSceneForeground(true)
        other.show(pane: pane)
        other.setAccessoryBarRequested(true)
        return other
    }

    func goOffline() async {
        actor.sink.yield(.state(.offline(reason: "r", sinceUnixMs: 1, willRetry: true, tailscaleDown: false)))
        let deadline = ContinuousClock.now + .seconds(3)
        while stores.hosts.isLive(host), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Input calls the core received (arm, disarm, send, sendOnce), in order.
    var inputLog: [String] { core.log }
}

@MainActor
@Suite struct ImagePasteControllerTests {
    private let image = PastedImage(data: Data([0x89, 0x50, 0x4E, 0x47]), format: .png)

    @Test func aFailedUploadSurfacesTheCoresMessageAndTypesNothing() async {
        let harness = await PasteHarness()
        harness.core.setOutcome(.failed(message: "mkdir: /srv/shots: Permission denied"))
        let paste = harness.imagePaste(directory: "/srv/shots")
        await paste.paste(image)
        #expect(paste.problem == .uploadFailed(message: "mkdir: /srv/shots: Permission denied"))
        #expect(paste.problem?.message == "mkdir: /srv/shots: Permission denied")
        #expect(!paste.isUploading)
        #expect(harness.inputLog.isEmpty)
    }

    @Test func aSuccessfulUploadTypesThePathOnceAsAOneShotPaste() async {
        let harness = await PasteHarness()
        let path = "/tmp/iwez/iwez-paste-20260927-221503-beef.png"
        harness.core.setOutcome(.uploaded(path: path))
        let paste = harness.imagePaste(directory: "/tmp/iwez")
        await paste.paste(image)
        #expect(harness.core.uploads == [
            PasteTestCore.Upload(bytes: image.data, fileName: "iwez-paste-20260927-221503-beef.png", directory: "/tmp/iwez"),
        ])
        #expect(paste.problem == nil)
        #expect(harness.inputLog == ["sendOnce 1 \([InputItem.paste(path)])"])
    }

    @Test func whileArmedThePathGoesUnderTheArmedGrantQuotedWhenNeeded() async {
        let harness = await PasteHarness()
        harness.core.setOutcome(.uploaded(path: "/home/alice/my shots/a.png"))
        harness.input.setAccessoryBarRequested(true)
        let paste = harness.imagePaste(directory: "~/my shots")
        await paste.paste(image)
        #expect(harness.inputLog == ["arm 1", "send 1 \(InputItem.paste("'/home/alice/my shots/a.png'"))"])
    }

    @Test func noImageOnThePasteboardSaysSoAndUploadsNothing() async {
        let harness = await PasteHarness()
        let paste = harness.imagePaste(directory: "/tmp/iwez")
        await paste.paste(nil)
        #expect(paste.problem == .noImage)
        #expect(harness.core.uploads.isEmpty)
    }

    @Test func anImageStillLoadingGoesToThePaneFocusedAtThePasteAndCountsAsInFlight() async {
        let harness = await PasteHarness()
        let path = "/tmp/iwez/iwez-paste-20260927-221503-beef.png"
        harness.core.setOutcome(.uploaded(path: path))
        let paste = harness.imagePaste(directory: "/tmp/iwez")
        let (loaded, finishLoading) = AsyncStream<Void>.makeStream()
        let image = image
        paste.paste(loading: {
            for await _ in loaded {}
            return image
        })
        #expect(paste.isUploading)
        harness.input.show(pane: PaneRef(host: harness.host, pane: 2))
        #expect(harness.input.focusedPane == PaneRef(host: harness.host, pane: 2))
        finishLoading.finish()
        let deadline = ContinuousClock.now + .seconds(3)
        while paste.isUploading || harness.inputLog.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!paste.isUploading)
        #expect(harness.core.uploads.count == 1)
        #expect(harness.inputLog == ["sendOnce 1 \([InputItem.paste(path)])"])
    }

    /// §10.5, §7.7: an image uploaded into a pane another window types into, or whose host no
    /// longer takes input, is on the host but not typed; the alert names its path.
    @Test func anUploadedPathThatCannotBeTypedIsNamedInTheAlert() async {
        let harness = await PasteHarness()
        let path = "/tmp/iwez/iwez-paste-20260927-221503-beef.png"
        harness.core.setOutcome(.uploaded(path: path))
        let other = harness.otherWindowTyping(into: harness.pane)
        let paste = harness.imagePaste(directory: "/tmp/iwez")
        await paste.paste(image)
        #expect(harness.core.uploads.count == 1)
        #expect(paste.problem == .notTyped(path: path))
        #expect(paste.problem?.message.contains(path) == true)
        #expect(harness.inputLog == ["arm 1"], "nothing typed between the other window's keys")

        other.show(pane: nil)
        harness.core.refuseInput()
        let refused = harness.imagePaste(directory: "/tmp/iwez")
        await refused.paste(image)
        #expect(harness.core.uploads.count == 2)
        #expect(refused.problem == .notTyped(path: path))
    }

    @Test func aHostThatIsNotLiveUploadsNothing() async {
        let harness = await PasteHarness()
        await harness.goOffline()
        let paste = harness.imagePaste(directory: "/tmp/iwez")
        await paste.paste(image)
        #expect(paste.problem == .notLive(host: "devhost"))
        #expect(harness.core.uploads.isEmpty)
        #expect(harness.inputLog.isEmpty)
    }

    /// review-m2-9 S9-4: with the host not live, a paste says so at once: nothing is loaded or
    /// encoded, and "Uploading image…" never shows.
    @Test func aPasteThatCannotUploadSaysSoBeforeLoadingTheImage() async {
        let harness = await PasteHarness()
        let loads = Mutex(0)
        let image = image
        let load: @Sendable () async -> PastedImage? = {
            loads.withLock { $0 += 1 }
            return image
        }
        await harness.goOffline()
        let offline = harness.imagePaste(directory: "/tmp/iwez")
        offline.paste(loading: load)
        #expect(offline.problem == .notLive(host: "devhost"))
        #expect(!offline.isUploading)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(loads.withLock { $0 } == 0)
        #expect(harness.core.uploads.isEmpty)
    }
}

@MainActor
@Suite struct SavedCommandAndWheelSendTests {
    @Test func aSavedCommandIsAPasteAndEnterToTheViewedPaneUnderAOneShotGrantArmedOrNot() async throws {
        let harness = await PasteHarness()
        harness.input.openSavedCommands()
        let sheet = try #require(harness.input.savedCommandSheet)
        #expect(sheet.pane == harness.pane)
        sheet.pick(SavedCommand(name: "new", template: "git worktree add ../{name} && cd ../{name}"))
        sheet.values["name"] = "feature"
        #expect(sheet.text == "git worktree add ../feature && cd ../feature")
        #expect(sheet.send())
        #expect(harness.input.savedCommandSheet == nil, "a command that went out closes the sheet")

        harness.input.setAccessoryBarRequested(true)
        harness.input.openSavedCommands()
        try #require(harness.input.savedCommandSheet).pick(SavedCommand(name: "", template: "ls"))
        #expect(harness.input.savedCommandSheet == nil, "a command without placeholders sends at once")
        let enter = InputItem.key(.enter, [])
        #expect(harness.inputLog == [
            "sendOnce 1 \([InputItem.paste("git worktree add ../feature && cd ../feature"), enter])", "arm 1", "sendOnce 1 \([InputItem.paste("ls"), enter])",
        ])
    }

    /// review-m2-11 #1: a Send that sends nothing (another window types into the pane, §7.7)
    /// keeps the sheet and its values and says why; once the pane is free, Send goes out.
    @Test func aRefusedSendKeepsTheSheetAndItsValuesAndSaysWhy() async throws {
        let harness = await PasteHarness()
        harness.input.openSavedCommands()
        let sheet = try #require(harness.input.savedCommandSheet)
        sheet.pick(SavedCommand(name: "new", template: "git worktree add ../{name} && cd ../{name}"))
        sheet.values["name"] = "feature"
        let other = harness.otherWindowTyping(into: harness.pane)
        #expect(!sheet.send())
        #expect(harness.input.savedCommandSheet === sheet)
        #expect(sheet.failure == SavedCommandText.heldElsewhere)
        #expect(sheet.values == ["name": "feature"])
        #expect(harness.inputLog == ["arm 1"])

        other.show(pane: nil)
        #expect(sheet.send())
        #expect(harness.input.savedCommandSheet == nil)
        #expect(harness.inputLog.last == "sendOnce 1 \([InputItem.paste("git worktree add ../feature && cd ../feature"), .key(.enter, [])])")
    }

    /// §7.11, §4.6: while the host is not live, Send is off and sends nothing; the values stay.
    @Test func sendIsOffWhileTheHostIsNotLive() async throws {
        let harness = await PasteHarness()
        harness.input.openSavedCommands()
        let sheet = try #require(harness.input.savedCommandSheet)
        #expect(sheet.unavailableReason == nil)
        await harness.goOffline()
        #expect(sheet.unavailableReason == SavedCommandText.notLive)
        sheet.pick(SavedCommand(name: "", template: "ls"))
        #expect(harness.input.savedCommandSheet === sheet)
        #expect(sheet.failure == SavedCommandText.notLive)
        #expect(harness.inputLog.isEmpty)
    }

    @Test func wheelNotchesGoOnlyUnderTheArmedGrantOfThatPane() async {
        let harness = await PasteHarness()
        let wheel = WheelNotches.items(.up, count: 2, at: (column: 3, row: 4))
        harness.input.sendWheel(wheel, to: harness.pane)
        #expect(harness.inputLog.isEmpty, "not armed: no wheel, and never a one-shot")
        harness.input.setAccessoryBarRequested(true)
        harness.input.sendWheel(wheel, to: PaneRef(host: harness.host, pane: 2))
        harness.input.sendWheel(wheel, to: harness.pane)
        #expect(harness.inputLog == ["arm 1"] + wheel.map { "send 1 \($0)" })
    }
}

@MainActor
@Suite struct GestureSettingsTests {
    @Test func bothPrototypeGesturesAreOffUntilSwitchedOnAndPersist() throws {
        let suite = "iwez.test.gestures.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        #expect(ContentGestureSettings(settings) == ContentGestureSettings())
        settings.twoFingerTabSwipe = true
        settings.pinchToOverview = true
        let reloaded = AppSettings(defaults: defaults)
        #expect(ContentGestureSettings(reloaded) == ContentGestureSettings(twoFingerTabSwipe: true, pinchToOverview: true))
        #expect(defaults.bool(forKey: "iwez.gestures.twoFingerTabSwipe"))
        #expect(defaults.bool(forKey: "iwez.gestures.pinchToOverview"))
    }

    private struct RunCutShort: Error {}

    /// An exercise run sets the switches for itself only: the user's saved choices never change,
    /// not even while the run is going (a run killed there leaves nothing behind), and the switches
    /// read as the user had them once it ends, also when it ends by throwing (§7.3, RUN-14).
    @Test(arguments: [false, true]) func aRunScopedChangeNeverReachesTheSavedSwitches(userHadThemOn: Bool) async throws {
        let suite = "iwez.test.gestures.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.twoFingerTabSwipe = userHadThemOn
        settings.pinchToOverview = userHadThemOn
        let user = ContentGestureSettings(twoFingerTabSwipe: userHadThemOn, pinchToOverview: userHadThemOn)

        await #expect(throws: RunCutShort.self) {
            try await settings.withRunScopedGestureSwitches {
                settings.twoFingerTabSwipe = !userHadThemOn
                settings.pinchToOverview = !userHadThemOn
                #expect(ContentGestureSettings(settings) != user, "the run's values take effect in the process")
                #expect(ContentGestureSettings(AppSettings(defaults: defaults)) == user, "nothing is saved mid-run")
                throw RunCutShort()
            }
        }
        #expect(ContentGestureSettings(settings) == user)
        #expect(ContentGestureSettings(AppSettings(defaults: defaults)) == user)

        await settings.withRunScopedGestureSwitches {
            settings.twoFingerTabSwipe = !userHadThemOn
            settings.pinchToOverview = false
        }
        #expect(ContentGestureSettings(settings) == user)
        #expect(ContentGestureSettings(AppSettings(defaults: defaults)) == user)
        settings.pinchToOverview = !userHadThemOn
        #expect(AppSettings(defaults: defaults).pinchToOverview == !userHadThemOn, "outside a run a change is saved")
    }
}
