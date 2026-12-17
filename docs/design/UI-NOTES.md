# DeadLoad window: implementation notes (design slice 4)

Status: 2026-11-04. The DeadLoad window lives in the existing tray exe (`src/tray`, .NET Framework
4.8 WinForms, one exe, no new package or runtime). It is built against
`docs/design/ENGINE-UI-CONTRACT.md` and `docs/design/DEADLOAD_DESIGN_SYSTEM.md` sections 3, 4, 6 and
7. This file records the decisions taken while building it, the contrast of every color pairing it
draws, the known limits and the QA checklist with its results.

## 1. Where things are

| File | What it holds |
|---|---|
| `src/tray/Ui/Theme.g.cs` | Generated tokens (`build/New-DeadLoadTokens.ps1` from `design/tokens.json`). |
| `src/tray/Ui/Theme.cs` | `Palette` (light, dark, high contrast), `ThemeManager` (theme detection, scale factor, fonts), native calls (dark title bar, dark scroll bars, focus cues). |
| `src/tray/Ui/Draw.cs` | Color mixing, rounded shapes, the focus ring, text measurement, the line glyphs. |
| `src/tray/Ui/Controls.cs` | `StackPanel`, `Card`, `ScrollHost`, `TextBlock`, `ThemedButton` (primary, secondary), `ButtonBar`, `Divider`, `RiskBadge`, `ResultMetric`, `CapacityBar`, `ProgressStrip`, `Notice`, `FactList`, `BrandMark`. |
| `src/tray/Ui/CategoryRow.cs`, `ItemTable.cs`, `NavRail.cs` | The category row with its expander, the sortable item table, the left navigation. |
| `src/tray/Ui/MainWindow.cs` | The window shell, the page base class, the shared view helpers. |
| `src/tray/Ui/CleanupPage.cs` | Analyze, Review, Clean and "This computer". |
| `src/tray/Ui/InfoPages.cs` | Details, History, About. |
| `src/tray/Ui/SettingsPage.cs` | Settings: the editor (five cards), the save flow, the full configuration table (UI-31 to UI-37). |
| `src/tray/Ui/Inputs.cs` | The editor's inputs: `ToggleRow` (switch), `ChoiceRow` (radio), `InputBox` (text, number, time), `DayPicker`, `FieldHeader`, `InlineMessage`, `FieldPanel`, `PairPanel`, the source and unsaved pills. |
| `src/tray/Ui/ConfirmDialog.cs`, `ConfirmCleanDialog.cs` | The confirmation dialog, and the one before a cleanup built on it. |
| `src/tray/Ui/Models.cs`, `SettingsModel.cs`, `Backend.cs` | Readers of `analysis.json`, `last-cleanup.json`, `configuration.json`, the ApplySettings result and the run history; the window's mirror of the catalog checks; the live backend (user actions, reports, the on-demand task, the elevated Save). |
| `src/tray/SettingsSaver.cs` | The only elevation in the tray: `ShellExecuteEx` "runas" of `-Action ApplySettings` (contract section 11). |
| `src/tray/MachineStatus.cs` | The mode of the scheduled runs with its source (registry or the configuration snapshot), the schedule and pressure arithmetic, and the sentences of "This computer". |
| `src/tray/UserPreferences.cs` | The user's own `HKCU\SOFTWARE\DeadLoad\Tray` values (first-run card dismissed) and the help and feedback links. |
| `src/tray/Ui/RenderHarness.cs`, `src/tray/Samples/*.json` | The hidden `--render-samples <outdir>` switch, its sample backend, the embedded samples. |
| `src/engine/Invoke-DeadLoadUserAction.ps1` | `-Action Configuration` (contract section 10) and `-Action ApplySettings` (section 11); the window's list of changeable settings is `src/engine/DeadLoad/Private/WindowSettings.ps1`. |

`ReportForm.cs` is gone: "View last report" opens the window's Details page.

## 2. Decisions

Numbered UI-11 to UI-30, continuing IMPLEMENTATION-PLAN.md section 2 (UI-1 to UI-10). These are
window implementation choices, not entries in the ARCHITECTURE decision register (D-ids).

- **UI-11. Shell.** Native title bar with the brand icon (the embedded multi-size ICO), a 200 px left rail
  (Cleanup, Details, History, Settings, About) and a status footer. One instance, owned by the
  tray: the bold top menu item "Open DeadLoad" and a double-click on the icon open Cleanup, "View
  last report" opens Details. Closing the window while Analyze or Clean runs only hides it (the
  tray shows the same window again with the result); exiting the tray disposes it.
- **UI-12. Rail.** Navy rail with a blue fill for the selected page, as the reference board shows (the
  design system allows the navy navigation variant). One tab stop: Up and Down (Home, End) change
  the page, Alt+1 to Alt+5 work anywhere in the window. The focus ring on the rail is the rail text
  color (white on navy): a blue ring would vanish into the blue selection.
- **UI-13. Theme.** Light or dark from `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`
  `AppsUseLightTheme` (absent means light), re-read on `SystemEvents.UserPreferenceChanged`; the
  view is rebuilt from page state, so nothing a user selected is lost. Dark mode sets
  `DwmSetWindowAttribute(20)` (19 on builds before 20H1) on the window and the dialog, and the
  `DarkMode_Explorer` theme on lists and text boxes (dark scroll bars). High contrast
  (`SystemInformation.HighContrast`) uses `SystemColors` only: buttons become standard system
  buttons, lists are drawn by Windows, the owner-drawn rows, badges and bars use the system window,
  text and highlight colors with outlines instead of tints.
- **UI-14. Scaling.** The window scales itself: every pixel metric goes through `ThemeManager.S()` and every
  font is created in pixels, from the window's DPI. `AutoScaleMode` is `None`, not `Dpi` as the
  slice brief suggested, on purpose: WinForms 4.8 does not auto-scale controls added after the form
  loaded (every category row and table is added after Analyze), and point-size fonts render at
  the system DPI, not the monitor's, under PerMonitorV2. `WM_DPICHANGED` is handled by the window
  (new factor, the suggested bounds, a rebuild). The manifest already declared PerMonitorV2.
- **UI-15. 150 percent renders.** `Form.Scale(1.5)` scales bounds but not fonts or owner-drawn metrics, so
  it would not show what a 144 DPI monitor shows. The harness sets the same factor the window uses
  at 144 DPI (`ThemeManager.RenderScale = 1.5` at 96 DPI) and builds every view with it.
- **UI-16. Fonts.** Segoe UI Variable Text for text and Segoe UI Variable Display for headings when
  installed, else Segoe UI; Cascadia Code, else Consolas, for paths and raw JSON. Semibold uses the
  installed semibold family (GDI truncates names to 31 characters: `Segoe UI Variable Display
  Semib`), else bold. **Tabular figures:** measured with GDI at 14 px, ten "1" digits are 59 px
  in Segoe UI Variable and 89 px like every other digit in Segoe UI, so size and count columns use
  Segoe UI (every digit one width) and are right aligned; the large metric number keeps the display
  face.
- **UI-17. Text measurement.** `TextRenderer.MeasureText` without a device context kept GDI's side padding
  despite `NoPadding` (measured: "8.0" at 28 px semibold, 56 px without a Graphics, 39 px with one);
  all measurement goes through one bitmap Graphics, as all drawing does.
- **UI-18. Focus.** Every focusable control shows a 2 px ring in `focusRing`, 2 px outside its body, and
  focus cues are on from the start (`WM_CHANGEUISTATE`). Buttons reserve the ring's room on every
  side; button bars "bleed" out by that room so the button bodies line up with the text (a negative
  margin did not move the bar in the first renders, so `StackPanel` applies the bleed itself).
- **UI-19. Category rows.** One tab stop per row: Space toggles the checkbox, Enter (or Right and Left)
  shows and hides the items, Up and Down move between rows. Routine rows with items start checked,
  Review rows unchecked; a row with nothing to clean shows a disabled box and "Nothing to clean here
  right now."; an unavailable row (Restricted, machine-wide, not deleting) has a lock in the
  checkbox column and no checkbox, with "Only the scheduled maintenance cleans this; not cleaned from
  here." for Restricted (UI-41) and the engine's `unavailableText` otherwise. Order: offered rows with items (Routine,
  then Review), then empty offered rows, then unavailable rows. Only checked, offered ids are sent
  to Clean; an id outside `[A-Za-z0-9._-]` is refused before any process starts.
- **UI-20. Review and Clean.** "Review Cleanup" is the only way to the Clean button and is disabled with
  nothing selected (no longer in report-only mode: machine report-only governs the scheduled runs,
  not the user's own Clean, ARCHITECTURE D39). The confirmation text is the brief's sentence with
  plural handling ("1 selected file across 1 category"); a folder item counts as its measured
  files. Cancel has the focus and is the Escape key; the dialog has no AcceptButton, so Enter
  never cleans unless the Clean button itself has the focus.
- **UI-21. Cancel.** Analyze can be canceled (the process is killed: Analyze is report-only and
  `analysis.json` is replaced atomically or not at all). Clean cannot: stopping partway would
  leave no `last-cleanup.json`; the view says so.
- **UI-22. Estimated and recovered.** The metric before Clean carries "Estimated" (analysis bytes); the
  Complete view carries "Recovered" (`freedBytes`) and says "of an estimated X". Volume free space
  is shown only as capacity, never as recovered.
- **UI-23. Skip reasons.** `Locked` is shown with the design system's copy "File in use; skipped."; other
  reasons show the engine's `reasonText`.
- **UI-24. Refusals and errors.** A refusal shows "Nothing was deleted." with the engine's reason (its
  "Nothing was deleted:" lead-in removed) and offers Analyze Again. A failure shows the message and
  stderr under "Technical details". Disabled (policy or engine off) names the real source
  ("Cleaning your own files is turned off by Group Policy." or "... in this computer's settings.",
  or "DeadLoad is turned off on this computer.", UI-41) and shows no Analyze button; the window re-reads `Tray.AllowCleanTemp` each
  time Cleanup is shown and before Analyze and Clean (the script re-checks it anyway).
- **UI-25. This computer.** Status of the machine (UI-39) and "Request a cleanup" when
  `Tray.AllowRequestCleanup` allows it. It shares the tray's
  requested-run watch (30 s polls for up to 90 minutes); the card updates when the new report
  lands, and the tray still shows its "Cleanup finished" notification.
- **UI-26. Configuration.** The Settings page runs `-Action Configuration`. The trace has 315 rows on a
  default install (measured, 26 KB of JSON), so the script writes
  `%LOCALAPPDATA%\DeadLoad\configuration.json` and prints only its path (contract section 10).
  It is not gated by any tray policy. The page shows section, setting, value and source (Policy,
  User policy, Local, Default; "Ignored (Policy: reason)" for a rejected value), read-only.
- **UI-27. Details and History.** Details lists the machine run per category (outcome, items found,
  recovered, skipped) with display names from the analysis or the installed engine's
  `Data\Defaults.psd1` (read as text with a pattern, never executed; the id when neither has it)
  and the user's last cleanup (deleted and skipped items), each with "Show raw report". History
  reads the newest 200 files of `%ProgramData%\DeadLoad\runs` and of `%LOCALAPPDATA%\DeadLoad\runs`
  plus `last-cleanup.json`, off the UI thread; unreadable files are counted and named as such.
- **UI-28. About.** (UI-42 adds the help and feedback links.) Icon, name, version (assembly, and the engine's `ModuleVersion` read from the
  installed manifest), the design system's short description, the license (MIT, no warranty) with
  the copyright line, the Autodesk trademark and no-affiliation notice, the repository link
  (opened in the browser only on click) and "No telemetry is collected." Verified: a search of
  `src/` for `http`, `WebClient`, `HttpClient`, `WebRequest`, `Invoke-WebRequest`,
  `Invoke-RestMethod`, `TcpClient`, `System.Net.` and `telemetry` finds only XML namespaces, the
  module's license URI, the About link and the About sentence.
- **UI-29. Tokens and derived colors.** One token was added: `font.sizePx.appPageTitle` = 24 (page
  titles; the design system allows 20 to 28). Derived, not tokens (all in `Theme.cs`): button hover
  and pressed (blue 12 and 24 percent toward black in light; 14 percent toward white and black in
  dark), the tone tints (token mixed into the card, 10 percent light, 14 percent dark), the tone
  text on tints (token 15 percent deeper in light, brighter in dark: the plain tokens on their tints
  measured 3.86 to 4.27:1), the secondary button outline (border mixed 55 percent toward slate in
  light, 35 percent toward secondary text in dark, for 3:1).
- **UI-30. Motion.** The only animation is the indeterminate progress segment (a 33 ms timer). With
  Windows animations off (`SystemInformation.UIEffectsEnabled` false) it is a row of static marks
  instead, never a partial fill that would read as a percentage. No transitions.
- **UI-31. Settings is an editor (supersedes the read-only part of UI-26).** Five cards hold the
  settings a standalone user needs without PowerShell (ARCHITECTURE D28): Mode, Schedule, Disk
  pressure, Categories, Notifications; the full effective configuration stays below as a table
  behind "Show All Settings". Every field shows its value in effect and a source pill (Group Policy,
  Local, Default; a lock glyph for policy) and, once edited, an "Unsaved" pill. A field whose source
  is `Policy` or `UserPolicy`, or that the engine does not list in `editable`, is drawn locked with
  the reason ("Set by Group Policy. Change it in the policy." or "Change with Group Policy or
  Set-DeadLoadSetting.") and is never sent. The window's list of fields, types and ranges comes
  from `configuration.json` (`editable`), so it cannot drift from the engine's catalog.
- **UI-32. Mode.** `General\Enabled` and `General\ReportOnly` are one choice: Off, Report only
  (measure and report, delete nothing), Clean up on schedule. An option that would need a value
  policy sets otherwise is unavailable, with the reason. Off keeps the report-only value in effect.
  When report-only is on (or DeadLoad is off) a notice at the top of the page says so and points
  to the Mode card; the Cleanup page's report-only notice now names the Settings page.
- **UI-33. Inputs.** Custom-drawn like the rest, tokens only, high contrast through the palette:
  the switch (thumb right when on: position, not color alone), radio rows (one tab stop, arrow keys
  move and select, unavailable options skipped), a borderless `TextBox` inside a drawn frame (unit at
  the right, danger border doubled when invalid, read-only and still focusable when locked), and day
  chips (filled with a check mark when chosen). Each reserves its focus ring's room and reaches out
  by it (`IBleed`), so bodies line up with the card text. Every one has a role, name, value or
  state, and a description with the help text, source, unsaved state and lock reason.
- **UI-34. Validation.** Values are checked as typed against the catalog's type and range
  (`editable`) and the Folders shape rules; a message appears under the field and Save stays off
  until every value is valid. Times accept `H:mm` and are sent as `HH:mm`; days are sent in week
  order. The elevated side checks everything again: nothing the window sends is trusted.
- **UI-35. Confirmation.** Turning on any `autocad.*` category, or any Review or Restricted one,
  opens a confirmation that quotes the category's own description, says what the scheduled
  maintenance will then do, and (MOVEBAK) where its folders come from; Cancel has the focus and
  leaves the switch off. `revit.collabcache` and `revit.oldversions` are read-only here. The MOVEBAK
  row carries its optional Folders field and "Use each user's MOVEBAK folder" switch, explaining
  that each user's own MOVEBAK folder is found from their AutoCAD settings.
- **UI-36. One Save.** Save Changes and Discard sit in a bar fixed above the status footer (the page
  scrolls; the bar does not). Save sends only the changed, unlocked fields in one elevated run
  (contract section 11): one approval prompt, owned by the window, whoever approves (the signed-in
  administrator, or another administrator's credentials). The page waits with a progress line and
  does not take input; then one notice lists what was saved (and as which account) and every change
  that was not, with its reason, which also appears under the field; unsaved edits stay, saved ones
  clear, and the configuration is read again. A canceled prompt is "Not saved" with every edit kept.
  Closing the window while it saves only hides it (UI-11).
- **UI-38. First-run card.** The Cleanup page starts with "Welcome to DeadLoad" until the user
  dismisses it (`HKCU\SOFTWARE\DeadLoad\Tray` `FirstRunDismissed` = 1; per user, never
  machine-wide): what DeadLoad does and never touches, the current mode with its source, and what
  the mode means. Report only or off, with the mode changeable: "Switch to Clean" (primary) runs
  the Settings page's save with only `General\ReportOnly` = 0 (and `General\Enabled` = 1 when off):
  one approval prompt, event 1004, the outcome in the card (switched, refused with the reason,
  canceled), then the window reads the configuration again. "Keep Report Only" (or "Keep It Off",
  or "Got It") dismisses. Policy sets the mode: a lock notice "The mode is locked. Group Policy
  sets the mode on this computer, so it can be changed only in the policy." and only "Got It".
  `Tray.AllowChangeSettings` 0: "The mode cannot be changed here." with the source and the
  cmdlet. Tab order: Switch, then the dismiss button; nothing is the default button. The tray
  shows "DeadLoad is set up" once per user (tray-state.json) until the card is dismissed; a click
  opens Cleanup. Renders `status\first-run-01` to `-07`.
- **UI-39. This computer (FR-15).** The card on Cleanup lists Mode (name and source), Next
  maintenance (from the effective `Schedule\MaintenanceDays` and `MaintenanceTime`, "today",
  "tomorrow" or the weekday and date, "; it will only measure." in report-only), Disk check (daily
  time and low-disk events), Free space against the pressure floor and target (the engine's
  larger-of rule; below the floor it says what the disk check does, or only measures), and Last
  run (mode name, time, result, then what it freed or, report-only, what a cleanup would remove).
  The window reads the configuration once per open with `-Action Configuration` (user context; no
  new privileged read, no network) and shares it with Settings; until then the mode comes from
  the registry (machine policy, local, default, as the engine resolves it) and the floor from
  `last-run.json`. Render `status\status-01`.
- **UI-40. Report-only everywhere (issue 5).** The tooltip's first line is "DeadLoad (report only)"
  or "DeadLoad (off)"; within NotifyIcon's 63 characters the last line drops its "today" or "3 days
  ago" before anything is cut. Every notification gets "Report-only mode: the scheduled cleanup
  deletes nothing." unless its text says report-only already. A report-only machine run is never
  "Freed nothing" or "0 bytes": the completion notification, "This computer", Details ("Would
  recover (measured)", per category "Measured" and "Would recover") and History (Result "Measured",
  Recovered "~2.3 GB" with a caption saying "~" marks what a cleanup would have freed) say what a cleanup would have removed
  (`Totals.CandidateBytes`, `Categories[].CandidateBytes`). The user's own Clean is not blocked by
  machine report-only (ARCHITECTURE D39): Results say so in a notice instead of disabling Review.
  "Clean my temp files" with nothing old enough says "No temp files were old enough to remove."
  Renders `status\status-02` to `-04`, `status\tray-02-texts-*` and `tray-text-*.txt`.
- **UI-41. Source-aware copy.** No window, tray or user-action text says "your administrator". A
  value Group Policy sets reads "set by Group Policy" / "turned off by Group Policy"; a local value
  "set in this computer's settings" / "turned off in this computer's settings"; a default "the
  default". "Administrator approval" (the UAC prompt) stays: that is what Windows asks for.
- **UI-42. Help and feedback.** The tray menu has a "Help and feedback" submenu after "View last
  report": Report a problem, Suggest a feature, Ask a question (the GitHub issue forms
  `bug-report.yml`, `feature-request.yml`, `question.yml`), Report a security issue (the security
  policy, private reporting), a separator, DeadLoad website, Release notes. The About page lists
  the same links in a "Help and feedback" card, each a keyboard-reachable link (Tab, Enter) with
  the destination in its accessible description. Every link opens in the browser only on click
  (UI-28 still holds: DeadLoad makes no network call of its own). The user guide link comes with
  the guide. Renders `status\tray-01-menu-help-*` and `status\status-05-about-help-*`.
- **UI-43. Read-only editor.** `Tray.AllowChangeSettings` 0 (ARCHITECTURE D40): the Settings page
  says "Changing settings in this window is turned off by Group Policy." (or "in this computer's
  settings"), every field is locked with that reason, the fixed Save bar is gone, and the Mode
  options are unavailable with the same reason. Render `status\settings-09-changes-forbidden-*`.
- **UI-37. Sample mode.** In the render harness Save never elevates ("Sample data: nothing is
  saved."); the harness shows the edited, invalid, confirmation, saved and canceled states from
  `configuration.json` and `apply-settings-result.json` (both marked as samples).

## 3. Contrast

WCAG 2.x ratios of every pairing the window draws in light and dark (computed from the token hex
values with the same mixing as `Draw.Blend`). Text needs 4.5:1 (all app text is 12 to 16 px, so no
large-text allowance is used); focus rings, outlines, checkboxes and the capacity bar need 3:1.

| Theme | Pairing | Foreground | Background | Ratio | Needed | Pass |
|---|---|---|---|---|---|---|
| Light | Body text on card | `#0F172A` | `#FFFFFF` | 17.85 | 4.5 | yes |
| Light | Body text on canvas | `#0F172A` | `#F8FAFC` | 17.06 | 4.5 | yes |
| Light | Secondary text on card | `#475569` | `#FFFFFF` | 7.58 | 4.5 | yes |
| Light | Secondary text on canvas | `#475569` | `#F8FAFC` | 7.24 | 4.5 | yes |
| Light | Muted text (legend, version) on card | `#64748B` | `#FFFFFF` | 4.76 | 4.5 | yes |
| Light | Muted text on canvas (footer) | `#64748B` | `#F8FAFC` | 4.55 | 4.5 | yes |
| Light | Page title (navy) on canvas | `#0B3B6F` | `#F8FAFC` | 10.74 | 4.5 | yes |
| Light | Primary button text on blue | `#FFFFFF` | `#0078D4` | 4.53 | 4.5 | yes |
| Light | Primary button text, hover | `#FFFFFF` | `#006ABB` | 5.56 | 4.5 | yes |
| Light | Primary button text, pressed | `#FFFFFF` | `#005BA1` | 6.97 | 4.5 | yes |
| Light | Secondary button text (navy) on card | `#0B3B6F` | `#FFFFFF` | 11.23 | 4.5 | yes |
| Light | Secondary button text, hover | `#0B3B6F` | `#F3F4F5` | 10.20 | 4.5 | yes |
| Light | Secondary button outline on card | `#838C98` | `#FFFFFF` | 3.40 | 3.0 | yes |
| Light | Rail text on navy | `#FFFFFF` | `#0B3B6F` | 11.23 | 4.5 | yes |
| Light | Rail text on hover | `#FFFFFF` | `#234F7D` | 8.45 | 4.5 | yes |
| Light | Rail selected text on blue | `#FFFFFF` | `#0078D4` | 4.53 | 4.5 | yes |
| Light | Rail focus ring (white) on navy | `#FFFFFF` | `#0B3B6F` | 11.23 | 3.0 | yes |
| Light | Badge Routine text | `#126D34` | `#E8F2EC` | 5.62 | 4.5 | yes |
| Light | Badge Review text | `#994708` | `#F8EEE6` | 5.63 | 4.5 | yes |
| Light | Badge Restricted text | `#9D1818` | `#F8E8E8` | 6.87 | 4.5 | yes |
| Light | Qualifier Estimated (blue) | `#0066B4` | `#E6F2FB` | 5.19 | 4.5 | yes |
| Light | Notice text on warning tint | `#0F172A` | `#F8EEE6` | 15.61 | 4.5 | yes |
| Light | Notice text on danger tint | `#0F172A` | `#F8E8E8` | 15.05 | 4.5 | yes |
| Light | Guarded line (warning) on card | `#994708` | `#FFFFFF` | 6.44 | 4.5 | yes |
| Light | Link on card | `#0078D4` | `#FFFFFF` | 4.53 | 4.5 | yes |
| Light | Focus ring on card | `#0078D4` | `#FFFFFF` | 4.53 | 3.0 | yes |
| Light | Focus ring on canvas | `#0078D4` | `#F8FAFC` | 4.33 | 3.0 | yes |
| Light | Checkbox outline on card | `#64748B` | `#FFFFFF` | 4.76 | 3.0 | yes |
| Light | Checked box (blue) on card | `#0078D4` | `#FFFFFF` | 4.53 | 3.0 | yes |
| Light | Capacity used (navy) on track | `#0B3B6F` | `#E5E7EB` | 9.07 | 3.0 | yes |
| Light | Table header text on canvas | `#475569` | `#F8FAFC` | 7.24 | 4.5 | yes |
| Light | Row text on selected row | `#0F172A` | `#DBECF9` | 14.77 | 4.5 | yes |
| Light | Disabled button text | `#64748B` | `#E5E7EB` | 3.84 | exempt | - |
| Dark | Body text on card | `#F1F5F9` | `#1E293B` | 13.35 | 4.5 | yes |
| Dark | Body text on canvas | `#F1F5F9` | `#0F172A` | 16.30 | 4.5 | yes |
| Dark | Secondary text on card | `#CBD5E1` | `#1E293B` | 9.85 | 4.5 | yes |
| Dark | Secondary text on canvas | `#CBD5E1` | `#0F172A` | 12.02 | 4.5 | yes |
| Dark | Muted text on card | `#94A3B8` | `#1E293B` | 5.71 | 4.5 | yes |
| Dark | Muted text on canvas | `#94A3B8` | `#0F172A` | 6.96 | 4.5 | yes |
| Dark | Primary button text on blue | `#0F172A` | `#60A5FA` | 7.02 | 4.5 | yes |
| Dark | Primary button text, hover | `#0F172A` | `#76B2FB` | 8.10 | 4.5 | yes |
| Dark | Primary button text, pressed | `#0F172A` | `#538ED7` | 5.29 | 4.5 | yes |
| Dark | Secondary button text on raised | `#F1F5F9` | `#263449` | 11.48 | 4.5 | yes |
| Dark | Secondary button outline on card | `#758293` | `#1E293B` | 3.74 | 3.0 | yes |
| Dark | Rail text on navy | `#F1F5F9` | `#0B3B6F` | 10.25 | 4.5 | yes |
| Dark | Rail text on hover | `#F1F5F9` | `#234F7D` | 7.71 | 4.5 | yes |
| Dark | Rail selected text on blue | `#0F172A` | `#60A5FA` | 7.02 | 4.5 | yes |
| Dark | Rail focus ring on navy | `#F1F5F9` | `#0B3B6F` | 10.25 | 3.0 | yes |
| Dark | Badge Routine text | `#65E393` | `#244245` | 6.68 | 4.5 | yes |
| Dark | Badge Review text | `#FCC945` | `#3D3E38` | 6.98 | 4.5 | yes |
| Dark | Badge Restricted text | `#F98686` | `#3D3343` | 5.01 | 4.5 | yes |
| Dark | Qualifier Estimated (blue) | `#78B2FB` | `#273A56` | 5.24 | 4.5 | yes |
| Dark | Notice text on warning tint | `#F1F5F9` | `#3D3E38` | 9.86 | 4.5 | yes |
| Dark | Notice text on danger tint | `#F1F5F9` | `#3D3343` | 10.93 | 4.5 | yes |
| Dark | Guarded line (warning) on card | `#FCC945` | `#1E293B` | 9.46 | 4.5 | yes |
| Dark | Link on card | `#60A5FA` | `#1E293B` | 5.75 | 4.5 | yes |
| Dark | Focus ring on card | `#60A5FA` | `#1E293B` | 5.75 | 3.0 | yes |
| Dark | Focus ring on canvas | `#60A5FA` | `#0F172A` | 7.02 | 3.0 | yes |
| Dark | Checkbox outline on card | `#94A3B8` | `#1E293B` | 5.71 | 3.0 | yes |
| Dark | Capacity used (blue) on track | `#60A5FA` | `#334155` | 4.07 | 3.0 | yes |
| Dark | Table header text on raised | `#CBD5E1` | `#263449` | 8.47 | 4.5 | yes |
| Dark | Row text on selected row | `#F1F5F9` | `#2D4465` | 9.02 | 4.5 | yes |
| Light | Inline error text on card | `#9D1818` | `#FFFFFF` | 8.15 | 4.5 | yes |
| Light | Source pill text on neutral tint | `#3C4859` | `#F0F1F3` | 8.21 | 4.5 | yes |
| Light | Input text on input fill | `#0F172A` | `#FFFFFF` | 17.85 | 4.5 | yes |
| Light | Input unit text on input fill | `#475569` | `#FFFFFF` | 7.58 | 4.5 | yes |
| Light | Input outline on card | `#838C98` | `#FFFFFF` | 3.40 | 3.0 | yes |
| Light | Invalid input outline on card | `#B91C1C` | `#FFFFFF` | 6.47 | 3.0 | yes |
| Light | Locked input text on disabled fill | `#475569` | `#E5E7EB` | 6.12 | 4.5 | yes |
| Light | Switch off: outline on card | `#64748B` | `#FFFFFF` | 4.76 | 3.0 | yes |
| Light | Switch off: thumb on card | `#475569` | `#FFFFFF` | 7.58 | 3.0 | yes |
| Light | Switch on: track on card | `#0078D4` | `#FFFFFF` | 4.53 | 3.0 | yes |
| Light | Switch on: thumb on track | `#FFFFFF` | `#0078D4` | 4.53 | 3.0 | yes |
| Light | Chosen day text on blue | `#FFFFFF` | `#0078D4` | 4.53 | 4.5 | yes |
| Light | Radio ring (chosen) on card | `#0078D4` | `#FFFFFF` | 4.53 | 3.0 | yes |
| Light | Quote bar on card | `#838C98` | `#FFFFFF` | 3.40 | 3.0 | yes |
| Dark | Inline error text on card | `#F98686` | `#1E293B` | 6.12 | 4.5 | yes |
| Dark | Source pill text on neutral tint | `#D3DBE6` | `#2F3A4C` | 8.22 | 4.5 | yes |
| Dark | Input text on input fill | `#F1F5F9` | `#263449` | 11.48 | 4.5 | yes |
| Dark | Input unit text on input fill | `#CBD5E1` | `#263449` | 8.47 | 4.5 | yes |
| Dark | Input outline on card | `#758293` | `#1E293B` | 3.74 | 3.0 | yes |
| Dark | Invalid input outline on card | `#F87171` | `#1E293B` | 5.29 | 3.0 | yes |
| Dark | Locked input text on disabled fill | `#CBD5E1` | `#334155` | 6.97 | 4.5 | yes |
| Dark | Switch off: outline on card | `#94A3B8` | `#1E293B` | 5.71 | 3.0 | yes |
| Dark | Switch off: thumb on card | `#CBD5E1` | `#1E293B` | 9.85 | 3.0 | yes |
| Dark | Switch on: track on card | `#60A5FA` | `#1E293B` | 5.75 | 3.0 | yes |
| Dark | Switch on: thumb on track | `#0F172A` | `#60A5FA` | 7.02 | 3.0 | yes |
| Dark | Chosen day text on blue | `#0F172A` | `#60A5FA` | 7.02 | 4.5 | yes |
| Dark | Radio ring (chosen) on card | `#60A5FA` | `#1E293B` | 5.75 | 3.0 | yes |
| Dark | Quote bar on card | `#758293` | `#1E293B` | 3.74 | 3.0 | yes |

Before the fix in UI-29 five pairings failed: the light Routine (4.27), Review (4.25) and
Estimated (3.86) badges, and the dark Restricted (4.18) and Estimated (4.33) badges; the secondary
button outline was 2.06 (light) and 1.93 (dark). High contrast uses the user's system colors, whose
contrast the user's theme decides.

## 4. Render harness

`DeadLoadTray.exe --render-samples <outdir>` (hidden; not in any menu or help) renders every view
and state from the embedded samples (`src/tray/Samples`: copies of the contract's examples, plus
an invented `last-run.json` and `configuration.json`, each marked `SAMPLE DATA` inside) in light
and dark at 100 and 150 percent, plus the high contrast code path at 100 percent, and writes
`index.txt` with each image's size and layout check (page preferred height against actual, scroll
bars). Its backend throws on any attempt to run a user action, read a real file or start the task.
The clock is fixed (2026-11-04 17:00 UTC) and motion is off, so renders repeat exactly. Two sample
variants are made in code and named as such: "partial, guarded" (result `Partial` and a guarded
message on Temporary files) and "empty" (no items). The Settings editor's states go to
`<outdir>\settings\` (light, dark and the high contrast path): as read (report-only notice, the
maintenance time, pressure floor and installation files set by policy), edited with invalid values,
the MOVEBAK confirmation, a partly refused Save, a canceled approval, the full table, and the
760 px window. Issues 5 and 15 add `<outdir>\status\` (light, dark and the high contrast path): the first-run card in
every state, "This computer" with a report-only run below the pressure floor, the results notice,
Details and History of that run, the About page's help links, the read-only editor, the tray menu
with Help and feedback open, and a sheet of every tooltip and notification text in report-only
mode (Windows draws the real tooltip and balloons; the same strings are in `tray-text-*.txt`). The
renders are in `out/ui-render/` (`out/` is not committed).

## 5. Known limits

- **Live run: Windows Sandbox only.** Analyze and Clean were not run against a real profile on the
  build workstation (by instruction). The end-to-end pass ran in Windows Sandbox on 2026-11-04 with
  a signed build and seeded files in every tier (temp, CER, Revit web cache, journals): Analyze,
  Review, the confirmation, Clean, Details, History, Settings and About, light and dark, all
  reported good by the tester. It ran as the sandbox's administrator account. Analyze and Clean as a
  separate standard user have not run live yet (the automated sandbox run covers only CleanTemp,
  CollectLogs and starting OnDemand as a standard user); the engine tests cover the logic.
- **Monitor DPI changes** are handled in code (`WM_DPICHANGED`, rebuild at the new factor) but were
  not tried on a second monitor; 150 percent is proven by the render scale only.
- **High contrast** was rendered through its code path with high contrast off, so the images show
  standard controls with ordinary system colors, not a contrast theme.
- **Renders** are full-length composites drawn with `DrawToBitmap`: the window's own title bar and
  scroll bar are not in them (a long page shows a 17 px empty strip where the scroll bar is); the
  dialog render draws its non-client area in the classic style, unlike the real DWM title bar.
- **Category names** in the machine report come from the installed `Defaults.psd1`; next to a
  development build (and in the renders) machine-only categories show their id (`windows.temp`).
- **Dark mode leftovers:** the list context menu ("Copy path", "Select all") and the tooltip are
  drawn by Windows in light colors.
- **High contrast lists** use the standard end ellipsis for paths, not the middle (path) ellipsis.
- **No cross-gate with the tray menu:** "Clean my temp files" from the menu can run while the window
  analyzes; the engine's own re-checks keep that safe (a removed item is reported `Missing`).
- **Screen readers** get names, roles, states and descriptions (rows are check buttons with value
  and expanded state, the rail is a page tab list); not yet tried with Narrator.
- **Link inset:** the About page link sits 4 px right of the text column (LinkLabel's own padding).
- **Settings Save** is proven end to end by the sandbox acceptance's elevated run of the same
  command line the tray builds (`WindowSettings` step) and by a standard user's refused run; the
  approval prompt itself (consent, credentials, cancel) was not driven by automation.
- **Settings page length:** five cards and 16 categories make a long page (about 3,300 px at 100
  percent); Save and Discard stay in view in the fixed bar.

## 6. QA checklist

Results of this slice. "Render" means verified in `out/ui-render`; "code" means verified by reading
the implementation, not by running it interactively.

- [x] One primary action per view: Analyze Storage, Review Cleanup, Clean Selected Items (render).
- [x] No Clean action outside Review and the confirmation dialog; no "Clean Up (X GB)" button (code, render 03 and 07).
- [x] Estimated before Clean, Recovered after it, never one number for both (render 03, 07, 10).
- [x] Confirmation text and title as specified; Cancel focused; Escape cancels; Enter on Cancel cancels (render 08, code).
- [x] "Deleted files are not moved to the Recycle Bin and cannot be restored by DeadLoad." on Review (render 07).
- [x] No reversibility, "100% safe" or Civil 3D claim anywhere in the window (search of `src/tray`).
- [x] Restricted rows: lock, no checkbox, "Managed by your administrator; not cleaned from here." (render 03).
- [x] Review rows start unchecked, Routine rows checked (render 03).
- [x] Guarded and partial analyses explained (render 05); empty state copy (render 06).
- [x] Skipped items listed with plain reasons, "File in use; skipped." for a locked file (render 10).
- [x] Refused and Disabled shown as clear messages (render 11, 12).
- [x] Risk shown as glyph plus text, never color alone (render 03; also in high contrast, render 03-highcontrast).
- [x] Capacity bar states its denominator ("41.0 GB free of 476.0 GB") (render 01).
- [x] Light and dark complete, dark title bar on window and dialog (render, code).
- [x] Contrast: 89 of 89 checked pairings pass (section 3; 28 added for the Settings editor).
- [x] 150 percent: no clipped or overlapping text, tables without needless scroll bars, no horizontal scroll bar (render *-150, `index.txt`).
- [x] Narrow window (760 px): summary stacks, rows switch to the compact layout (render 17).
- [x] Visible focus ring on buttons, rows, rail, tables (render: rail and dialog; code: all).
- [x] Keyboard: Tab order follows the visual order (button bars set TabIndex); rail Up/Down and Alt+1..5; rows Space/Enter/arrows; tables Ctrl+C, Ctrl+A, column click sort (code).
- [x] Reduced motion: no animation with Windows animations off (code; renders use it).
- [x] No telemetry (search, UI-28).
- [x] Sources 7-bit ASCII (`[^\x00-\x7F]` search of `src/tray`, the script, the tests, the tokens).
- [x] Build with 0 warnings (TreatWarningsAsErrors); `--self-test` exit 0 with the new parser checks.
- [x] `tests/UserAction.Tests.ps1`: 29 passed on Windows PowerShell 5.1 and on PowerShell 7.
- [x] Settings editor (2026-12-07): every field shows its value and source; policy-set fields locked with the reason (maintenance time, pressure floor, installation files in the sample); report-only notice at the top pointing to Mode; invalid values marked with a message and Save off; the MOVEBAK confirmation quotes the description with Cancel focused; partly refused and canceled saves explained; light, dark, the high contrast path, 760 px (render `settings\settings-01` to `-07`).
- [x] `tests/ApplySettings.Tests.ps1`, `tests/UserAction.Tests.ps1`, `tests/Settings.Tests.ps1`: 112 passed on Windows PowerShell 5.1 and on PowerShell 7 (2026-12-07).
- [x] Windows Sandbox acceptance with an unsigned build (2026-12-07): 177 checks, 169 passed; the 8 failures are the unsigned build's signature checks (and the AllSigned step, which needs a signing certificate). The `WindowSettings` step (9 checks: allowlist, policy and invalid rejections, registry, event 1004 per change, the Maintenance trigger moved at once and reset back, the result file's ACL) and the standard user's refused ApplySettings pass.
- [x] Issues 5 and 15 (2026-12-17): first-run card (report-only, clean, locked by policy, changes turned off, off, switched, canceled), "This computer" (mode and source, next maintenance, disk check, pressure, last run), report-only results notice, Details and History of a report-only run, About help links, read-only Settings, tray menu with Help and feedback, tooltip and notification texts in report-only mode: light, dark and the high contrast path inspected (render `status\`); no "your administrator" in `src/tray` or the user-action script; `--self-test` covers the schedule and pressure arithmetic, the 63-character tooltip and the report-only notification line.
- [ ] Narrator pass (not done).
- [ ] Real high contrast theme and a second monitor at another DPI (not available here).
- [x] End-to-end window run in Windows Sandbox (2026-11-04, signed build, tester-confirmed).
