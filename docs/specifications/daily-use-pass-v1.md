# Daily-use pass

What changed after going through every screen as someone who opens the app each day, and how each
point is checked. `DESIGN.md` holds the visual rules; this file holds the behaviour.

| # | When | The app shall | Checked by |
|---|---|---|---|
| 1 | Calendar shows a month | total and list that month only | `calendarMonthLimitsEntries` |
| 2 | a month is drawn | put each day under its weekday, with the week starting as Settings says | `aMonthGridPutsEveryDayUnderItsWeekday`, `weekdayHeadingsFollowTheDisplayLanguage` |
| 3 | Calendar opens | show the latest month with entries, never a future one | `theCalendarOpensOnTheLatestMonthWithEntriesNotOnAFutureOne` |
| 4 | a day is picked, then picked again | narrow the list to it, then show the month | `pickingADayInTheCalendarNarrowsTheListAndPickingItAgainDoesNot` |
| 5 | a screen is picked with no ledger open | say why it is empty and what to do | `aScreenPickedWithoutALedgerSaysWhyItIsEmpty` |
| 6 | a ledger has no entries | show the next step on Overview, not zeros | `aNewLedgerStartsWithTheNextStepNotWithZeros` |
| 7 | the ledger is read-only | offer Edit in the toolbar of every screen that can change something | `everyListScreenBeginsEditingFromItsToolbar` |
| 8 | a form is open | save on Return once it can be saved, and cancel on Escape | `aFormAnswersEscapeAndReturn` |
| 9 | a sidebar folder's heading is clicked | open it | `aSidebarFolderOpensFromItsHeading` |
| 10 | the latest entries are from an earlier month | name that month instead of "this month" | `aFigureFromAnOlderMonthIsNotCalledThisMonths` |
| 11 | a balance is shown in whole units | never show less than one unit as zero | `aBalanceWithoutPaiseIsNeverShownAsZero` |
| 12 | a receipt is chosen | show the photo or first page, or say it can't be shown | `aReceiptPreviewIsScaledDownAndABrokenFileIsNotDrawn` |
| 13 | the app is packaged | be named "Ledger Atlas" in the menu bar | `scripts/package-dmg.sh` fails otherwise |
| 14 | New is pressed on an empty, read-only screen | begin editing and open the form | `anEmptyScreensNewButtonOpensTheFormFromReadOnly` |
| 15 | amounts are hidden | not read or draw the receipt, nor the text found on it | `hidingAmountsHidesTheReceiptItself` |
| 16 | sample data is opened on any day | show three months up to today, nothing later and no overdue rent | `theSampleLedgerRunsUpToToday` |
| 17 | some accounts are in another currency than Overview's figures | say how many aren't counted | `overviewSaysWhichAccountsItDoesNotAddUp` |
