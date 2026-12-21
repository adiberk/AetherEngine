import Testing
@testable import AetherEngine

/// After the output has left, the reload waits for the route and the display to stay back
/// (`OutputReturnWatch`), whatever the title's range, and the display is read back without HDR
/// (`DisplayCriteriaController.displayIsBack`); a fresh start whose switch to the default mode never
/// came while the display was away is not one (`afterTheDefaultMode`).
@Suite("The output's return")
struct OutputReturnWatchTests {
    typealias Watch = OutputReturnWatch

    @Test("The reload waits until the route and the display have both stayed back for heldForMs; a break starts the hold again")
    func bothHeldBack() {
        var watch = Watch()
        // 2026-12-21, 11:20: the route back first, the display (Match Content read on) 1.8 s later.
        #expect(watch.read(atMs: 0, outputBack: true, displayBack: false) == .waiting)
        #expect(watch.read(atMs: 1_800, outputBack: true, displayBack: true) == .waiting)
        #expect(watch.read(atMs: 2_500, outputBack: true, displayBack: false) == .waiting, "the display left again")
        #expect(watch.read(atMs: 2_600, outputBack: true, displayBack: true) == .waiting)
        #expect(watch.read(atMs: 2_600 + Watch.heldForMs - 100, outputBack: true, displayBack: true) == .waiting)
        #expect(watch.read(atMs: 2_600 + Watch.heldForMs, outputBack: true, displayBack: true) == .back(afterMs: 2_600 + Watch.heldForMs))
    }

    @Test("Past longestMs the return gives up and names what is still away; both back at the limit, the hold is let finish")
    func givesUp() {
        var route = Watch()
        _ = route.read(atMs: 0, outputBack: false, displayBack: false)
        #expect(route.read(atMs: Watch.longestMs, outputBack: false, displayBack: true) == .outputAway)
        var display = Watch()
        _ = display.read(atMs: 0, outputBack: true, displayBack: false)
        #expect(display.read(atMs: Watch.longestMs, outputBack: true, displayBack: false) == .displayAway)
        var late = Watch()
        _ = late.read(atMs: 0, outputBack: false, displayBack: false)
        #expect(late.read(atMs: Watch.longestMs - 500, outputBack: true, displayBack: true) == .waiting)
        #expect(late.read(atMs: Watch.longestMs + 100, outputBack: true, displayBack: true) == .waiting)
        #expect(late.read(atMs: Watch.longestMs - 500 + Watch.heldForMs, outputBack: true, displayBack: true)
                == .back(afterMs: Watch.longestMs - 500 + Watch.heldForMs))
    }

    @Test("An SDR title's display is back only once Match Content reads on again; HDR criteria need the display eligible for HDR too; with no criteria written, nothing tells")
    func theDisplayReadsBackWithoutHDR() {
        // 11:20:18.265: matching=off hdrEligible=yes, for SDR criteria: not back.
        #expect(!DisplayCriteriaController.displayIsBack(wroteCriteria: true, lastWasHDR: false, matching: false, hdrEligible: true))
        #expect(DisplayCriteriaController.displayIsBack(wroteCriteria: true, lastWasHDR: false, matching: true, hdrEligible: false))
        #expect(!DisplayCriteriaController.displayIsBack(wroteCriteria: true, lastWasHDR: true, matching: true, hdrEligible: false))
        #expect(DisplayCriteriaController.displayIsBack(wroteCriteria: true, lastWasHDR: true, matching: true, hdrEligible: true))
        #expect(DisplayCriteriaController.displayIsBack(wroteCriteria: false, lastWasHDR: false, matching: false, hdrEligible: false))
    }

    @Test("No switch to the default mode with the display away at some reading is not a fresh start; with it back throughout, the panel was there already")
    func aMissedSwitchIsNotAFreshStart() {
        #expect(DisplayCriteriaController.afterTheDefaultMode(started: true, stayedBack: false) == .switched)
        #expect(DisplayCriteriaController.afterTheDefaultMode(started: false, stayedBack: true) == .alreadyThere)
        #expect(DisplayCriteriaController.afterTheDefaultMode(started: false, stayedBack: false) == .displayLeft)
    }
}
