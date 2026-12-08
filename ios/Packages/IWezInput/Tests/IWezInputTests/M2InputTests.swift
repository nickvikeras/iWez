import Foundation
import IWezModel
import Testing
@testable import IWezInput

@Suite struct SavedCommandTemplateTests {
    @Test func placeholdersAreUniqueInFirstAppearanceOrder() {
        let template = SavedCommandTemplate("git fetch {remote} && git switch -c {name} {remote}/{name}")
        #expect(template.placeholders == ["remote", "name"])
        #expect(SavedCommandTemplate("ls -la").placeholders.isEmpty)
    }

    @Test func aDoubleBracedNameIsTheLiteralName() {
        let template = SavedCommandTemplate("echo {{literal}} {x}")
        #expect(template.placeholders == ["x"])
        #expect(template.render(values: ["x": "1"]) == "echo {literal} 1")
    }

    /// RUN-36: only `{identifier}` is a placeholder; shell and awk braces go out as written.
    @Test func braceTextOtherThanAnIdentifierIsLiteral() {
        for text in [
            "awk '{print $1}'", "echo ${HOME} ${PATH}", "echo {a,b}", "echo {a-b} { name } {1st} {}",
            "awk '{if (x) {print $2}}'", "tail {", "echo }", "echo {{a-b}}",
        ] {
            let template = SavedCommandTemplate(text)
            #expect(template.placeholders.isEmpty, "\(text)")
            #expect(template.render(values: [:]) == text)
        }
    }

    @Test func placeholdersSitAmongLiteralBraces() {
        let awk = SavedCommandTemplate("awk '{print $1}' {file} ${HOME}/{_dir2}")
        #expect(awk.placeholders == ["file", "_dir2"])
        #expect(awk.render(values: ["file": "log", "_dir2": "d"]) == "awk '{print $1}' log ${HOME}/d")
        let nested = SavedCommandTemplate("echo { {a{b} c}")
        #expect(nested.placeholders == ["b"])
        #expect(nested.render(values: ["b": "B"]) == "echo { {aB c}")
    }

    @Test func aPlaceholderWithoutAValueRendersEmpty() {
        let template = SavedCommandTemplate("git switch -c {name} {base}")
        #expect(template.render(values: ["name": "feature", "base": "main"]) == "git switch -c feature main")
        #expect(template.render(values: ["name": "feature"]) == "git switch -c feature ")
        #expect(template.render(values: ["name": "", "base": ""]) == "git switch -c  ")
    }

    @Test func valuesAreInsertedVerbatim() {
        let template = SavedCommandTemplate("echo {a} {b}")
        #expect(template.render(values: ["a": "{b}", "b": "{{x}}"]) == "echo {b} {{x}}")
    }
}

@Suite struct DPadTrackerTests {
    @Test func aTapSendsNothing() {
        var tracker = DPadTracker()
        #expect(tracker.move(to: CGPoint(x: 4, y: -3), at: at(10)) == nil)
        #expect(tracker.tick(at: at(1_000)) == nil)
        tracker.end()
        #expect(tracker.tick(at: at(2_000)) == nil)
    }

    @Test func aSwipeSendsOneArrowPerDirection() {
        let swipes: [(CGPoint, DPadDirection)] = [
            (CGPoint(x: 0, y: -40), .up), (CGPoint(x: 0, y: 40), .down),
            (CGPoint(x: -40, y: 5), .left), (CGPoint(x: 40, y: -5), .right),
        ]
        for (translation, direction) in swipes {
            var tracker = DPadTracker()
            var sent: [DPadDirection] = []
            let halfway = CGPoint(x: translation.x / 2, y: translation.y / 2)
            sent += [tracker.move(to: halfway, at: at(20)), tracker.move(to: translation, at: at(60))].compactMap { $0 }
            sent += [tracker.tick(at: at(100))].compactMap { $0 }
            tracker.end()
            sent += [tracker.tick(at: at(1_000))].compactMap { $0 }
            #expect(sent == [direction])
        }
    }

    @Test func aHeldDragRepeatsAtItsGearsInterval() {
        var tracker = DPadTracker()
        #expect(tracker.move(to: CGPoint(x: 20, y: 0), at: at(0)) == .right)
        #expect(tracker.gear == .slow)
        #expect(tracker.tick(at: at(299)) == nil)
        #expect(tracker.tick(at: at(300)) == .right)
        #expect(tracker.tick(at: at(449)) == nil)
        #expect(tracker.tick(at: at(450)) == .right)

        #expect(tracker.move(to: CGPoint(x: 50, y: 0), at: at(460)) == nil)
        #expect(tracker.gear == .medium)
        #expect(tracker.tick(at: at(600)) == .right)
        #expect(tracker.tick(at: at(674)) == nil)
        #expect(tracker.tick(at: at(675)) == .right)

        #expect(tracker.move(to: CGPoint(x: 100, y: 0), at: at(680)) == nil)
        #expect(tracker.gear == .fast)
        #expect(tracker.tick(at: at(750)) == .right)
        #expect(tracker.tick(at: at(779)) == nil)
        #expect(tracker.tick(at: at(780)) == .right)

        #expect(tracker.move(to: CGPoint(x: 5, y: 0), at: at(790)) == nil)
        #expect(tracker.tick(at: at(2_000)) == nil)
    }

    @Test func turningSendsTheNewArrowAndWaitsTheDelayAgain() {
        var tracker = DPadTracker()
        #expect(tracker.move(to: CGPoint(x: 20, y: 0), at: at(0)) == .right)
        #expect(tracker.move(to: CGPoint(x: -20, y: 0), at: at(100)) == .left)
        #expect(tracker.tick(at: at(399)) == nil)
        #expect(tracker.tick(at: at(400)) == .left)
    }

    @Test func theAxisHoldsNearTheDiagonal() {
        var tracker = DPadTracker()
        #expect(tracker.move(to: CGPoint(x: 20, y: 20), at: at(0)) == .right)
        #expect(tracker.move(to: CGPoint(x: 22, y: 27), at: at(10)) == nil)
        #expect(tracker.direction == .right)
        #expect(tracker.move(to: CGPoint(x: 22, y: 28), at: at(20)) == .down)
        #expect(tracker.move(to: CGPoint(x: 30, y: 28), at: at(30)) == nil)
        #expect(tracker.direction == .down)
        #expect(tracker.move(to: CGPoint(x: 36, y: 28), at: at(40)) == .right)

        var upward = DPadTracker()
        #expect(upward.move(to: CGPoint(x: -12, y: -14), at: at(0)) == .up)
    }
}

@Suite struct MarkedTextCompositionTests {
    private func items(_ committed: String?) -> [InputItem] {
        committed.map { SoftKeyboardMapper.items(forInsertText: $0, modifiers: []) } ?? []
    }

    @Test func markedTextIsNotSentUntilUnmarked() {
        var composition = MarkedTextComposition()
        composition.setMarkedText("hel", selectedRange: NSRange(location: 3, length: 0))
        #expect(composition.markedText == "hel")
        #expect(composition.length == 3)
        #expect(items(composition.unmarkText()) == [.paste("hel")])
        #expect(composition.markedText == nil)
        #expect(composition.unmarkText() == nil)
    }

    @Test func replacedMarkedTextCommitsOnlyTheFinalText() {
        var composition = MarkedTextComposition()
        composition.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0))
        composition.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        composition.setMarkedText("你", selectedRange: NSRange(location: 1, length: 0))
        #expect(items(composition.unmarkText()) == [.key(.character("你"), [])])

        composition.setMarkedText("hello wor", selectedRange: NSRange(location: 9, length: 0))
        #expect(items(composition.insertText("hello world")) == [.paste("hello world")])
        #expect(composition.markedText == nil)
    }

    @Test func clearingMarkedTextCommitsNothing() {
        var composition = MarkedTextComposition()
        composition.setMarkedText("ab", selectedRange: NSRange(location: 2, length: 0))
        composition.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0))
        #expect(composition.unmarkText() == nil)
    }

    @Test func editsInsideMarkedTextStayLocal() {
        var composition = MarkedTextComposition()
        composition.setMarkedText("helo", selectedRange: NSRange(location: 4, length: 0))
        #expect(composition.replace(NSRange(location: 3, length: 1), with: "lo") == nil)
        #expect(composition.markedText == "hello")
        let deletedLocally = composition.deleteBackward()
        #expect(deletedLocally)
        #expect(composition.markedText == "hell")
        #expect(items(composition.unmarkText()) == [.paste("hell")])

        let deletedWithNothingMarked = composition.deleteBackward()
        #expect(!deletedWithNothingMarked)
        #expect(composition.replace(NSRange(location: 0, length: 0), with: "ok") == "ok")
    }
}
