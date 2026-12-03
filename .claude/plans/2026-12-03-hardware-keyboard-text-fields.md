# Hardware keyboard in text fields (iOS, first implementation)

Spec: `code` repo, `docs/specs/hardware-keyboard-text-fields.md`. Android ports this against the
rows below.

## Spike findings (iPhone 17e sim, iOS 27.2)

- A vertical `TextField` (`axis: .vertical`) fires `onSubmit` on Return key-up, then resigns. It
  inserts no newline. Option+Return inserts a newline natively and keeps focus.
- `.onKeyPress` returning `.handled` on key-down does not stop that `onSubmit` + resign. The
  field has already resigned when `onSubmit` runs, so `.onSubmit { focus = true }` takes focus
  back but the keyboard visibly starts to close and comes back up (recorded on device after
  the first build; FocusState and logs had missed it).
- Tried and failed to remove that dip: a synchronous `becomeFirstResponder()` in `onSubmit`,
  returning `.handled` on key-up, and a `UIKeyCommand` for Return with
  `wantsPriorityOverSystemBehavior`. The command fires on key-down, but `VerticalTextView`
  still submits and resigns on key-up. Untried: a `TextEditor` composer, whose Return
  `.handled` does stop (see below).
- Shift+Return: `UITextInput.insertText("\n")` on the first responder, plus the refocus.
- Soft-keyboard Return never reaches `.onKeyPress`. With the refocus it types `\n` and keeps focus
  (row 8).
- Marked text: Return arrives with `markedTextRange != nil`. Returning `.ignored` leaves it to the
  IME (row 7).
- `TextEditor`: `.handled` + `insertText("\n")` gives exactly one newline. Tab types `\t` unless
  consumed.
- Single-line `TextField`: the system moves focus on Tab and Shift+Tab.
- Esc reaches `.onKeyPress`. On a plain screen the default does nothing. In a `.sheet` or
  `.fullScreenCover`, `.ignored` lets the platform dismiss. `.handled` + blur means the first Esc
  blurs and the second dismisses.
- XCUITest: `typeKey("\n", modifierFlags:)` arrives as hardware Return. `typeKey(.return)` never
  reaches the field. `.enter` arrives as Ctrl+C. Esc can't be sent.

## Shape

- `FlipcashUI/Modifiers/HardwareKeyboard.swift`:
  - the pure `HardwareKeyAction.resolve(key:modifiers:phase:hasMarkedText:field:handlesEscape:)`;
  - the modifiers `hardwareReturn` (composers), `hardwareKeyboardFocus` (Bool) and
    `hardwareKeyboardFocus(_:equals:previous:next:)` (enum focus);
  - a window probe that finds the focused `UITextInput` and also works in the share extension.
- Refocus after `onSubmit` is guarded on the current focus. A submit that clears focus
  (`ShareToChatsSheet.invite()`) keeps it cleared.
- Composer Esc order: `ConversationComposer.escapeStep(isAttachPanelOpen:isEditing:)`, which
  checks the panel, then the edit, then drops focus.

## Row results (iOS)

| # | Result | Proof |
|---|---|---|
| 1, 9 | Sends, clears, focus stays. **Known issue:** the keyboard dips and comes back on each Return and Shift+Return. | UI test, device |
| 2 | `hi\n`, nothing sent | UI test |
| 3 | Nothing typed, focus stays | UI test |
| 4, 5, 6 | Follows `showsSubmit` (`canSubmit`) | unit |
| 7 | Every key goes to the IME while it holds marked text | unit only |
| 8 | Soft Return types `\n` and keeps focus. Not recorded, so it may dip the same way. | spike |
| 10 | Repeats consumed | unit only |
| 11 | **Deviation, accepted:** Tab is consumed and focus stays in the composer. The chat screen has no next focusable field. | unit, device |
| 12 | Esc closes the attach menu, and focus and text stay | unit, device |
| 13 | Esc cancels the edit | unit |
| 14 | Esc drops focus and keeps the text | unit, device (composer, EditBio, ProfileName on the You tab, UsernameLookup on the Chat tab) |
| 15 | Fields that only ever show in a sheet or cover pass Esc through (`escapeDropsFocus: false`, or left unwired). Tips-stack fields drop focus: the first Esc blurs, and in the sheet copy of that stack the second dismisses. | unit |
| 16 | Share bar: Shift+Tab goes to search. The search field moves forward natively. | unit |
| 17, 18 | Single-line Return is left to `onSubmit` | unit |
| 19 | Multi-line Return types `\n`, Tab types nothing, focus stays | unit, device (EditBio) |

## Skipped fields

- EnterPhone and ConfirmPhone: they are shown both inside and outside a sheet.
- `.searchable` fields: native.
- ChatSearchScreen: it is in a sheet, so the native behaviour already satisfies row 18.
- Single-line fields that only ever show in a sheet or cover, where Return is already
  `onSubmit`, Tab is native and F3 leaves Esc to the platform, so the modifier would change
  nothing: PaymentRequest's name field (full-screen cover), EnterEmail (VerifyInfoScreen, which
  every caller presents with `.sheet`) and the emoji picker's search (reaction sheet).
- ReportFlow is wired with `escapeDropsFocus: false`: all five callers present it in a
  `.fullScreenCover`.

## Tips stack

`Stack.tips.isTabHosted` is true: the Chat tab hosts it, and `present(.tips)` shows the same
stack in a sheet only from surfaces without a tab bar. Its fields (UsernameLookup,
NewPublicGroup, EditGroupName, EditGroupDescription, ProfileName) use the default Esc, which
drops focus. In the sheet copy, the first Esc blurs and the second dismisses.

## Settled

- CurrencySendFlow (`.currencySendRecipient`) is on the `.balance` stack and Withdraw on `.you`.
  Both are tab-hosted, so Esc drops focus there.
