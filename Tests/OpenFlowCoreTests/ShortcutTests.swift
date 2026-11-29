import XCTest
@testable import OpenFlowCore

final class ShortcutTests: XCTestCase {
    // Raw CGEventFlags values.
    let fnFlag: UInt64 = 0x800000
    let rightOption: UInt64 = 0x80000 | 0x40
    let leftOption: UInt64 = 0x80000 | 0x20
    let leftControl: UInt64 = 0x40000 | 0x1
    let rightControl: UInt64 = 0x40000 | 0x2000
    let leftShift: UInt64 = 0x20000 | 0x2
    let rightCommand: UInt64 = 0x100000 | 0x10
    let leftCommand: UInt64 = 0x100000 | 0x8

    func testParsesSidesFromEventFlags() {
        XCTAssertEqual(ModifierKeys(eventFlags: rightOption), .rightOption)
        XCTAssertEqual(ModifierKeys(eventFlags: leftOption | rightCommand), [.leftOption, .rightCommand])
        XCTAssertEqual(ModifierKeys(eventFlags: rightControl), .rightControl)
        XCTAssertEqual(ModifierKeys(eventFlags: fnFlag | leftShift), [.fn, .leftShift])
        XCTAssertEqual(ModifierKeys(eventFlags: 0x80000), .leftOption, "Family flag without a side bit assumes left")
        XCTAssertEqual(ModifierKeys(eventFlags: 0x100), [], "Non-modifier bits are ignored")
    }

    func testDisplayChips() {
        XCTAssertEqual(KeyShortcut.fnKey.chipLabels, ["fn 🌐"])
        XCTAssertEqual(KeyShortcut(modifiers: .rightOption).chipLabels, ["Right ⌥"])
        XCTAssertEqual(KeyShortcut(modifiers: .leftControl).chipLabels, ["Left ⌃"])
        XCTAssertEqual(KeyShortcut(modifiers: [.leftControl, .rightOption]).chipLabels, ["⌃", "⌥"])
        XCTAssertEqual(KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.space).chipLabels, ["⌥", "Space"])
        XCTAssertEqual(KeyShortcut(modifiers: [.leftCommand, .leftShift], keyCode: 40).displayString, "⇧ ⌘ K")
        XCTAssertEqual(KeyShortcut.escape.displayString, "Esc")
        XCTAssertEqual(KeyShortcut(keyCode: 111).displayString, "F12")
    }

    func testSingleModifierIsSideSpecificCombosAreNot() {
        let ro = KeyShortcut(modifiers: .rightOption)
        XCTAssertTrue(ro.matchesModifiers(.rightOption))
        XCTAssertFalse(ro.matchesModifiers(.leftOption), "Left ⌥ must not trigger a Right ⌥ shortcut")
        XCTAssertFalse(ro.matchesModifiers([.rightOption, .leftShift]), "Extra modifiers don't match")

        let ctrlOpt = KeyShortcut(modifiers: [.leftControl, .leftOption])
        XCTAssertTrue(ctrlOpt.matchesModifiers([.rightControl, .leftOption]))
        XCTAssertFalse(ctrlOpt.matchesModifiers(.leftControl))
        XCTAssertFalse(ctrlOpt.matchesModifiers([.leftControl, .leftOption, .leftCommand]))
        XCTAssertTrue(ctrlOpt.isHeld([.leftControl, .leftOption, .leftCommand]))
    }

    func testKeyShortcutMatchingIgnoresFnAndSides() {
        let optSpace = KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.space)
        XCTAssertTrue(optSpace.matchesKey(KeyCodes.space, pressed: .rightOption))
        XCTAssertTrue(optSpace.matchesKey(KeyCodes.space, pressed: [.leftOption, .fn]))
        XCTAssertFalse(optSpace.matchesKey(KeyCodes.space, pressed: [.leftOption, .leftShift]))
        XCTAssertFalse(optSpace.matchesKey(KeyCodes.returnKey, pressed: .leftOption))
        XCTAssertTrue(KeyShortcut.escape.matchesKeyAllowingExtraModifiers(KeyCodes.escape, pressed: .fn), "Esc cancels even while fn is held")
    }

    func testMatcherFnHoldAndCommandUpgrade() {
        var m = ShortcutMatcher(bindings: .defaults)
        XCTAssertEqual(m.flagsChanged(.fn), [.holdDown(command: false)])
        XCTAssertEqual(m.flagsChanged([.fn, .leftShift]), [.commandUpgrade])
        XCTAssertEqual(m.flagsChanged([.fn, .leftShift]), [], "Upgrade fires once")
        XCTAssertEqual(m.flagsChanged(.fn), [])
        XCTAssertEqual(m.flagsChanged([]), [.holdUp])
    }

    func testMatcherCommandFirstThenRelease() {
        var m = ShortcutMatcher(bindings: .defaults)
        XCTAssertEqual(m.flagsChanged(.leftShift), [])
        XCTAssertEqual(m.flagsChanged([.leftShift, .fn]), [.holdDown(command: true)])
        XCTAssertEqual(m.flagsChanged(.fn), [], "Releasing ⇧ while fn is held keeps command mode going")
        XCTAssertEqual(m.flagsChanged([]), [.holdUp])
    }

    func testMatcherOtherKeysEscapeAndRepeat() {
        var m = ShortcutMatcher(bindings: .defaults)
        _ = m.flagsChanged(.fn)
        XCTAssertEqual(m.keyDown(KeyCodes.leftArrow, pressed: .fn, isRepeat: false), [.otherKey])
        XCTAssertEqual(m.keyDown(KeyCodes.escape, pressed: .fn, isRepeat: false), [.cancel])
        XCTAssertEqual(m.keyDown(40, pressed: [], isRepeat: true), [])
    }

    func testMatcherKeyComboHoldAndDedicatedHandsFree() {
        let bindings = ShortcutBindings(
            pushToTalk: KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.space),
            handsFree: KeyShortcut(modifiers: [.leftControl, .leftOption]),
            command: KeyShortcut(modifiers: [.leftOption, .leftShift], keyCode: KeyCodes.space),
            cancel: KeyShortcut(modifiers: .leftCommand, keyCode: 47))
        var m = ShortcutMatcher(bindings: bindings)
        XCTAssertEqual(m.flagsChanged(.leftOption), [])
        XCTAssertEqual(m.keyDown(KeyCodes.space, pressed: .leftOption, isRepeat: false), [.holdDown(command: false)])
        XCTAssertEqual(m.keyDown(KeyCodes.space, pressed: .leftOption, isRepeat: true), [])
        XCTAssertEqual(m.keyUp(KeyCodes.space), [.holdUp])
        XCTAssertEqual(m.keyDown(KeyCodes.space, pressed: [.leftOption, .leftShift], isRepeat: false), [.holdDown(command: true)])
        XCTAssertEqual(m.keyUp(KeyCodes.space), [.holdUp])
        XCTAssertEqual(m.flagsChanged([.leftOption, .rightControl]), [.handsFreeToggle])
        XCTAssertEqual(m.flagsChanged([.leftOption, .rightControl]), [], "Toggle fires on the press edge only")
        _ = m.flagsChanged([])
        XCTAssertEqual(m.keyDown(KeyCodes.escape, pressed: [], isRepeat: false), [.otherKey], "Esc is not cancel when cancel was remapped")
        XCTAssertEqual(m.keyDown(47, pressed: .leftCommand, isRepeat: false), [.cancel])
    }

    func testControlCommandAndControlShiftStillStop() {
        let bindings = ShortcutBindings(
            pushToTalk: KeyShortcut(modifiers: [.leftControl, .leftCommand]),
            handsFree: KeyShortcut(modifiers: [.leftControl, .leftShift]),
            command: KeyShortcut(modifiers: [.rightOption, .rightShift]),
            cancel: .escape
        )
        var m = ShortcutMatcher(bindings: bindings)
        XCTAssertEqual(m.flagsChanged([.leftControl, .leftCommand]), [.holdDown(command: false)])
        XCTAssertEqual(m.flagsChanged([]), [.holdUp])
        XCTAssertEqual(m.flagsChanged([.leftControl, .leftShift]), [.handsFreeToggle])
        XCTAssertEqual(m.flagsChanged([.leftControl]), [])
        XCTAssertEqual(m.flagsChanged([.leftControl, .leftShift]), [.handsFreeToggle], "Pressing the hands-free chord again is a new edge")
        XCTAssertEqual(m.keyDown(KeyCodes.escape, pressed: [.leftControl, .leftShift], isRepeat: false), [.cancel])
    }

    func testMatcherHandsFreeSupersedesHeldModifier() {
        let bindings = ShortcutBindings(pushToTalk: KeyShortcut(modifiers: .rightControl), handsFree: KeyShortcut(modifiers: [.rightControl, .rightOption]))
        var m = ShortcutMatcher(bindings: bindings)
        XCTAssertEqual(m.flagsChanged(.rightControl), [.holdDown(command: false)])
        XCTAssertEqual(m.flagsChanged([.rightControl, .rightOption]), [.holdAborted, .handsFreeToggle])
        XCTAssertEqual(m.flagsChanged([]), [])
    }

    func testMatcherSideSpecificAndCommandDisabled() {
        var m = ShortcutMatcher(bindings: ShortcutBindings(pushToTalk: KeyShortcut(modifiers: .rightCommand)), commandEnabled: false)
        XCTAssertEqual(m.flagsChanged(.leftCommand), [], "Left ⌘ (e.g. ⌘C) must not start a Right ⌘ shortcut")
        XCTAssertEqual(m.flagsChanged([]), [])
        XCTAssertEqual(m.flagsChanged(.rightCommand), [.holdDown(command: false)])
        XCTAssertEqual(m.flagsChanged([.rightCommand, .leftShift]), [], "Command mode disabled: no upgrade")
        XCTAssertEqual(m.flagsChanged([]), [.holdUp])
    }

    func testModifierOnlyCancel() {
        var m = ShortcutMatcher(bindings: ShortcutBindings(cancel: KeyShortcut(modifiers: .rightCommand)))
        XCTAssertEqual(m.flagsChanged(.rightCommand), [.cancel])
        XCTAssertEqual(m.flagsChanged([]), [])
    }

    func testCaptureModifierOnlyAndCombos() {
        var c = ShortcutCapture()
        XCTAssertNil(c.flagsChanged(.fn))
        XCTAssertEqual(c.flagsChanged([]), .recorded(.fnKey))

        c = ShortcutCapture()
        XCTAssertNil(c.flagsChanged(.leftControl))
        XCTAssertNil(c.flagsChanged([.leftControl, .rightOption]))
        XCTAssertNil(c.flagsChanged(.rightOption), "Releasing one key keeps the peak combo")
        XCTAssertEqual(c.flagsChanged([]), .recorded(KeyShortcut(modifiers: [.leftControl, .rightOption])))

        c = ShortcutCapture()
        XCTAssertNil(c.flagsChanged(.rightOption))
        XCTAssertEqual(c.flagsChanged([]), .recorded(KeyShortcut(modifiers: .rightOption)))

        c = ShortcutCapture()
        _ = c.flagsChanged(.leftOption)
        XCTAssertNil(c.keyDown(58), "Modifier key codes are ignored")
        XCTAssertEqual(c.keyDown(KeyCodes.space), .recorded(KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.space)))

        c = ShortcutCapture()
        XCTAssertEqual(c.keyDown(KeyCodes.escape), .aborted)
        c = ShortcutCapture()
        _ = c.flagsChanged(.leftOption)
        XCTAssertEqual(c.keyDown(KeyCodes.escape), .recorded(KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.escape)))
    }

    func testConflictsAndSystemShortcuts() {
        XCTAssertTrue(ShortcutConflicts.warnings(for: .defaults).isEmpty, "Defaults are conflict-free")

        var b = ShortcutBindings.defaults
        b.handsFree = .fnKey
        let dup = ShortcutConflicts.warnings(for: b)
        XCTAssertTrue(dup.contains { $0.action == .handsFree && $0.severity == .conflict })

        b = .defaults
        b.pushToTalk = KeyShortcut(modifiers: .leftCommand, keyCode: KeyCodes.space)
        XCTAssertTrue(ShortcutConflicts.warnings(for: b).contains { $0.action == .pushToTalk && $0.message.contains("Spotlight") })
        XCTAssertEqual(ShortcutConflicts.systemConflict(KeyShortcut(modifiers: .rightCommand, keyCode: KeyCodes.space)), "Spotlight")
        XCTAssertNil(ShortcutConflicts.systemConflict(KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.space)))

        b = .defaults
        b.pushToTalk = KeyShortcut(keyCode: 0)
        XCTAssertTrue(ShortcutConflicts.warnings(for: b).contains { $0.message.contains("without modifiers") })
        b.pushToTalk = KeyShortcut(keyCode: 105)
        XCTAssertFalse(ShortcutConflicts.warnings(for: b).contains { $0.message.contains("without modifiers") }, "F13 alone is fine")

        b = .defaults
        b.pushToTalk = KeyShortcut(modifiers: .leftCommand)
        XCTAssertTrue(ShortcutConflicts.warnings(for: b).contains { $0.action == .pushToTalk && $0.severity == .caution })

        b = .defaults
        b.cancel = KeyShortcut(modifiers: [.fn, .rightShift])
        XCTAssertTrue(ShortcutConflicts.warnings(for: b).contains { $0.action == .cancel && $0.severity == .conflict }, "Cancel equal to command (sides ignored for combos)")
        XCTAssertFalse(KeyShortcut(modifiers: .rightOption).overlaps(KeyShortcut(modifiers: .leftOption)))
    }

    func testSettingsMigrationFromLegacyTrigger() throws {
        let fn = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"triggerKey":"fn"}"#.utf8))
        XCTAssertEqual(fn.shortcuts, .defaults)

        let ro = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"triggerKey":"rightOption"}"#.utf8))
        XCTAssertEqual(ro.shortcuts.pushToTalk, KeyShortcut(modifiers: .rightOption))
        XCTAssertEqual(ro.shortcuts.command.modifiers.families, [.option, .shift])
        XCTAssertNil(ro.shortcuts.handsFree)
        XCTAssertEqual(ro.shortcuts.cancel, .escape)

        let custom = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"triggerKey":"customShortcut","shortcutModifiers":"controlOption","shortcutKeyCode":49}"#.utf8))
        XCTAssertEqual(custom.shortcuts.pushToTalk, KeyShortcut(modifiers: [.leftControl, .leftOption], keyCode: 49))
        XCTAssertEqual(custom.shortcuts.command.modifiers.families, [.control, .option, .shift])
        XCTAssertEqual(custom.shortcuts.command.keyCode, 49)

        let modsOnly = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"triggerKey":"customShortcut","shortcutModifiers":"controlShift","shortcutKeyCode":65535}"#.utf8))
        XCTAssertEqual(modsOnly.shortcuts.pushToTalk, KeyShortcut(modifiers: [.leftControl, .leftShift]))
        XCTAssertEqual(modsOnly.shortcuts.command.modifiers.families, [.control, .shift, .command])

        var settings = AppSettings()
        settings.shortcuts.handsFree = KeyShortcut(modifiers: .rightCommand)
        settings.shortcuts.pushToTalk = KeyShortcut(modifiers: .leftOption, keyCode: KeyCodes.space)
        let round = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(round.shortcuts, settings.shortcuts)
    }
}
