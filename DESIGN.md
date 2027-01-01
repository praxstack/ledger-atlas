# Ledger Atlas Design System

Status: **accepted 2026-11-03** (Prax approved the "Pro look", mock at https://claude.ai/artifact/V1TbBn828ASQ1BBokD91Qc). This file governs every visual and interaction decision in the Mac app. Code tokens live in `Sources/LedgerAtlasMacUI/Design/`; when this file and the code disagree, fix one of them in the same pull request.

## 1. Product intent

Ledger Atlas is a private, local-first money manager for people who want the speed and exactness of a Mac app and keep their whole Money Manager history. It should look like a shipping, award-level pro app: calm, precise and dense, with numbers as the hero.

Product promises the interface makes visible:

- Every amount is exact, aligned, and carries its currency.
- Every import is reviewed before it writes. Imported rows say where they came from.
- Every destructive or history-changing action states its consequence.
- Source files stay read-only. Nothing in a ledger goes to the internet. Two things use a network, and both are off until the person turns them on: exchange rates, which download one public list, and the phone and iPad view, which shows figures to devices on the home network.

## 2. The look in five rules

1. **Glass on navigation only, with light behind it.** The sidebar floats as a glass panel and toolbar controls sit in glass capsules (macOS 26 Liquid Glass; system materials on macOS 15). Glass shows what is behind it, so the window backdrop carries a soft colour field across its top and content scrolls under the toolbar; over a flat canvas the glass reads as a grey box. Content (cards, tables, the inspector) is solid, so figures stay crisp. Never stack glass on glass.
2. **One accent, used sparingly.** Deep teal marks selection, focus and the single primary action on a surface. Neutral greys do everything else.
3. **Colour means something.** Green = money in. Red = over budget, a negative balance, an error or a destructive action. Spending is plain ink. Category colours are clear, distinct hues, and appear only as keys, thin bars and icon tiles.
4. **Numbers set like a bank's.** Tabular figures, tight tracking on large figures, the currency symbol and fraction at reduced strength so whole units read first, a true minus sign (−, U+2212), rupees always in Indian grouping (₹4,83,676.30).
5. **Density with air.** 40 pt table rows, hairline separators, a 4 pt grid, shared left edges from sidebar to inspector.
6. **One hero per screen.** The figure a screen exists for (net worth, left to spend) is set at 48 pt straight on the backdrop, with no card around it. Everything else is smaller and quieter.
7. **Controls answer the pointer.** Buttons and selectable rows show a soft fill on hover and a deeper one on press, at once.

## 3. Tokens

Source: `LedgerTheme.swift`. Every colour resolves for light, dark, and both Increase Contrast appearances. Every text colour reaches 4.5:1 on the canvas and cards, and 7:1 with Increase Contrast (`themeTextColoursMeetContrastMinimums`).

### 3.1 Colour

| Token | Light | Dark | Use |
|---|---|---|---|
| `canvas` | `#F5F5F4` | `#121315` | Window content background behind every screen |
| `recessed` | `#F0F0EE` | `#0D0E10` | Inspector, drop zones (below the canvas in both looks) |
| `card` | `#FFFFFF` | `#1C1E21` | Cards on the canvas (above it in both looks) |
| `ink` | `#1D1D1F` | `#F5F5F7` | Primary text, spending amounts |
| `inkSecondary` | `#515154` | `#C7C7CC` | Secondary text |
| `inkTertiary` | `#69696D` | `#9E9EA3` | Labels, captions, axis text |
| `hairline` | black 8% | white 9% | Separators (22% / 26% with Increase Contrast) |
| `inkQuiet`, `positiveQuiet`, `negativeQuiet` | their colour, faded only as far as 4.5:1 allows on the canvas, cards and the backdrop's colour field | same | The currency symbol and paise of a figure |
| `fieldFill` | black 6% | white 10% | Fields, chips, segmented items |
| `hoverFill` | black 4.5% | white 7% | Under a button or selectable row while the pointer is over it. Not on a selected Transactions row, where both fills together leave text below 4.5:1 |
| `hoverEdge` | none, 50% black with Increase Contrast | none, 50% white with Increase Contrast | A line around `hoverFill`. With Increase Contrast the fill itself is fainter (3% and 5%), so that every text colour keeps 7:1 on it |
| `washAccent`, `washPositive`, `washWarm` | `#5FD6DC` 16%, `#7FE3AE` 13%, `#FFC08A` 14.5% | `#1C8FB0` 34%, `#2CAA74` 19%, `#C45A30` 24% | The backdrop's three glows. Nothing under Increase Contrast. Their strength is capped: every text colour still reaches 4.5:1 anywhere on the field (`themeTextColoursStayReadableOverTheBackdrop`) |
| `accent` | `#09747D` | `#4FC3CE` | Selection, focus, primary action |
| `accentSoft` | accent 11% | accent 16% | Chosen days and tokens, provenance note |
| `onSelection` | AppKit's selected-row text | same | Everything on a row the system fills with the person's accent colour (`ledgerRowInk`) |
| `selectionFill` | accent at 7% | accent at 15% | A selected row in the sidebar and in Transactions, with a solid accent bar at its leading edge |
| `positive` | `#1B774A` | `#4CC985` | Money in |
| `negative` | `#BA3E2B` | `#FF7A66` | Over budget, negative balance, errors |
| `warning` | `#975B00` | `#F0A83C` | Needs review |

Palette (clear, distinct hues), light / dark: blue `#3E73E0`/`#6C9BFF`, orange `#CC6A12`/`#F59A4C`, green `#289458`/`#5DCB8A`, yellow `#A87C00`/`#E6B93F`, violet `#7C5CE0`/`#A98CF5`, teal `#118E98`/`#39BFC8`, rose `#D9487A`/`#F06C92`, slate `#6E7885`/`#95A0AE`, plum `#B04FA8`/`#DD8AD6`, brown `#8C5A3C`/`#C99A78`. Each stands out 3:1 from the canvas, cards and the colour field (`paletteColoursStandOutFromEverySurface`).

What a category's colour says (`LedgerCategoryColours`):

- **Spending**: each main category has its own of seven hues (blue, orange, yellow, violet, teal, plum, brown) while there are free ones; after that the least used is shared. Categories take them in the person's order, so one added in the app recolours no other. Closing, renaming or reordering one can recolour a few others, and so can an update from the phone that adds one in the middle. Subcategories wear their main category's colour, and a budget its category's.
- **Income** is always `positive`, the green of its amounts. No spending category is green, and a name that stands for both spending and income takes the spending colour.
- **Slate** is money that was moved or has no category yet: transfers, adjustments, split purchases (their parts have the colours) and unfiled entries.
- Two parts of one split never look alike: the later one by name moves to a free hue, on every screen alike.

Tags, goals and receipts pick one of the same seven hues by name (`LedgerTheme.swatch(for:)`). Accounts have their own rule (`accountSwatches`). A finished step is the accent, not green.

### 3.2 Type

SF Pro only (system font); no bundled faces. Every style is a **system text style**, never a fixed point size, so text follows the Mac's text size and display zoom (enforced by `everyFontIsASystemTextStyle`). The hero figure is the one exception: no macOS text style is large enough, so `MoneyText` scales 48 pt with the Large Title style (`@ScaledMetric`, checked by `heroFigureScalesWithTextSize`). Money uses `MoneyText`, which adds tabular figures and tightens large figures.

| Style | Text style | Use |
|---|---|---|
| `hero` | 48 pt semibold, scaled with Large Title | The one hero figure on a screen (net worth) |
| `display` | Large Title, bold | Welcome and empty-state titles |
| `figureLarge` | Title, semibold | Inspector amount |
| `figure` | Title 2, semibold | Key figures in cards |
| `screenTitle` | Title 3, bold | Screen titles |
| `cardTitle` | Headline | Card and section titles |
| `body` / `bodyEmphasis` | Body / Body medium | Rows, labels, row amounts |
| `secondary` | Callout | Secondary lines, sidebar balances |
| `caption` | Subheadline | Captions, axis labels |

### 3.3 Space, shape, size

- Spacing: 2, 4, 8, 12, 16, 20, 24, 32.
- Radius: control 7, row 8, group 10, card 14, panel (sidebar, sheets) 16. Corners are concentric with the window.
- Rows: table 40, compact 28, sidebar 27. Icon tile 28. Inspector width 320. Sidebar 240–300.
- Screens: one column of cards (`LedgerCardColumn`, 24 pt gutter, up to 760 pt, centred in a wider window); paragraphs up to 560 pt (about 80 characters).

## 4. Components

All in `Sources/LedgerAtlasMacUI/Design/`.

- **MoneyText**: sizes `hero`, `large`, `figure`, `row`, `small`, `caption`; sign styles `negativeOnly` (balances), `always` (transactions, cash flow), `never` (limits). Tone `automatic` colours only money in, and red for negative balances when `negativeIsAlert` is set. VoiceOver reads the plain formatted amount.
- **LedgerBackdrop**: the window background the root view paints once behind every screen: the canvas with three soft glows across the top 460 pt (teal over the middle, green from the trailing edge, warm from the leading edge). Fixed to the window (content scrolls over it), left out under Reduce Transparency, nothing under Increase Contrast. Text may sit anywhere on it: the glows are tuned so every text colour keeps 4.5:1. Screens add no fill of their own (`ledgerCanvas()` only marks them).
- **ledgerHoverHighlight()**: the hover fill for buttons and selectable rows. Not for rows that do nothing when clicked.
- **ledgerCard()**: solid card, hairline edge, 14 pt corners, 20 pt padding.
- **ledgerGroupBox()**: key-value box inside cards, sheets and the inspector.
- **ledgerGlassCapsule() / ledgerGlassPanel()**: floating glass; solid card fill under Reduce Transparency.
- **LedgerPrimaryButtonStyle**: one per surface. **LedgerSecondaryButtonStyle** for the rest. Destructive actions use the system destructive role. A disabled button turns quiet grey (`fieldFill` with an `inkTertiary` label), so it never looks ready to press; no opacity, so it follows Increase Contrast. Every button style draws an accent ring while it has the keyboard focus (`LedgerFocusRing`), a little further out on the accent-filled one.
- **LedgerChip**: filter tokens above tables.
- **LedgerCardHeader**: title left (header trait), quiet detail or link right.
- **LedgerColorKey**: 8 pt rounded square for categories and accounts.
- **LedgerIconTile**: 28 pt tile with an SF Symbol or payee initials on a 16% tint.
- **LedgerProgressTrack**: budgets and shares; over 100% turns red and marks the limit.
- **Screen chrome** (`LedgerScreenChrome.swift`): **LedgerCardColumn** (the scrolling column of cards most screens are), **LedgerEmptyState** (56 pt icon tile in the accent, title, one sentence, the actions that get you out), **LedgerSessionEmptyState** (no ledger / loading / unavailable, with the **Open Ledger…** button), **LedgerActionBar** (recessed bar under a list: one primary, the rest secondary, status or failure beside them), **LedgerRow** and **LedgerRowDivider**, **LedgerKeyValue** (label left, value right, in a group box), **LedgerBadge** (small capsule: Hidden, Paused, Closed), **LedgerFigure** (caption over a MoneyText), **LedgerStatusLine** (failure in red with a warning symbol, otherwise a quiet sentence), **LedgerSurfaceRowList** (title-and-detail rows for the data-backed screens).
- **LedgerSummaryStrip** of **LedgerSummaryFigure**s: the figures line at the top of a screen (caption over figure, baseline-aligned, the key figure last and largest). `.ledgerReadableWidth()` caps a paragraph at about 80 characters.
- **LedgerFormSheet** (`LedgerFormSheet.swift`): every small form is this sheet: a title that names what it makes, the fields, then Cancel and one primary button at the bottom right. Return saves once the form can be saved, Escape cancels. `LedgerFormNote` is the quiet sentence under a field; `LedgerTagToggles` scrolls above eight tags, so the buttons never leave the screen.
- **ledgerEditToolbar()**: the one way into editing, on every screen that can change something: an **Edit** button (pencil, title shown) in the toolbar while the ledger is read-only. An empty screen shows its own New button instead, which begins editing and opens the form.
- **LedgerButtonRow**: buttons side by side that stack when the card is too narrow.
- **LedgerDisclosureCard**: a card folded to its title and one line until opened, for figures most people don't need each time.
- **Guards** (`LedgerDesignGuardTests`): no system colours, no raw `rawLiteral` amounts on screen, no `.caption`/`.footnote` fonts. Files that still have them are listed with a count that may only go down.

## 5. Layout

- **Window**: `NavigationSplitView`. Sidebar is a floating glass panel (system sidebar style on macOS 26). Minimum window 900 × 560; the inspector collapses before the table truncates.
- **Sidebar**: a short list, not a site map. Search at the top, drawn as a field (⌘K). Then the six places of daily use, always open: Overview, Transactions, To Review, Budgets, Insights, Recurring. Then Accounts: All Accounts and each account with its live balance, in the person's group order (closed and hidden accounts left out; a negative balance on an asset account is red). Balances there are in whole units (₹12,450), except one under a whole unit, which keeps its paise so it never reads as zero. Then two folders, closed until wanted and open while one of their screens is showing, with the whole heading as the button and a chevron that always shows (while a folder can't close, its heading is plain text at full contrast, without the chevron): Organise (Categories, Tags & Memos, Transfers, Installments, Receipts) and Import & Backup (Import Review, Backup & Restore, Phone & iPad, Get Started). The pinned rows sit outside the list, with a hairline above the lower ones, so list rows never scroll through them. The chosen row is a faint accent fill with a bar at its leading edge, like a chosen entry in Transactions, and an accent line goes round it while the sidebar has the keyboard focus, which a click gives it too. Settings is pinned at the bottom (⌘,), and under it one quiet line, "Made with ♥ by Prax", opens About. A closed folder hides its rows from the arrow keys, so the Go menu lists every screen (⌘1 to ⌘6 for the six daily places). Until a ledger is open, every screen but Settings and About is the welcome, which offers the import itself, so the sidebar's import card shows only on those two; picking a screen keeps the welcome with a line at the top saying why that screen is empty.
- **Toolbar**: screen title and subtitle on the left; on the right, glass capsule groups: period (‹ October 2026 ›), scope (Month / Quarter / Year), view controls, then Import and **+ New** (primary). Transactions leaves Import out (File menu, ⇧⌘I): its views, Edit, New and the inspector button fill the toolbar at the default window size, and none may end up in the overflow menu. In a window narrower than 1,100 pt the views fold into one menu, so the buttons stay. Content that scrolls under the toolbar fades out just below the subtitle, so it never reads through the title.
- **Overview**: across the top, straight on the backdrop with no card: net worth (hero figure, change this month), a 3M / 6M / 1Y range picker (only the ranges that show something different, and none when there is one), the net-worth line chart (moving the pointer over it shows that month's close) and the In / Spending / Saved strip, each with a line of detail. Below, three columns that fold to two and then one: Where it went (category tiles with share bars), Recent, and Budgets (the budget nearest its limit as a ring, the rest as tracks) with Cash flow. When the latest entries are from another month the figures name it ("in October"), never "this month", and the chart starts at the first month that has a figure. A ledger without entries shows the next step instead of zeros.
- **Transactions**: a month at a time. It follows the setting "Month starts on day", like Insights and Budgets: with any day but the 1st the month is named by its first and last day, and the list, the bars, Calendar, Months and the comparison all cover those days. The month's header sits on the backdrop: ‹ December 2026 › (the name is a menu with every month and All time; ⌘[ and ⌘] step), spending as the hero figure with money in and net beside it, how that compares with the same days of the month before, and a bar per day (pressing one shows only that day; VoiceOver has a button for each day with entries). Where the list is too narrow for all of it, the bars go first, then net, then money in; a caption or an amount never wraps or shrinks. Under it the month's entries by day, "Today" and "Yesterday" in words, with day totals; after the last row the list goes on to the month before. There are no pages: a list of all time grows with "Show more".
  - **Rows** (`TransactionRow`, also in Search): the same five things in the same places: the category's tile, who was paid, the category, the account, the amount. From 760 pt of width the category and account are columns; under that they go below the name. The name is the note's first line without its `<…>` words, which show as Labels in the inspector and stay searchable; the note itself never changes. Without a note the category is the name, said once. A row shows at most one state in words (Refund) and a dot while it waits for review. A transfer says "Moved, not spent".
  - **Split purchases** are one row on their day, with a colour key per category (the first five); its triangle (or →) shows the parts under it, and the inspector shows a bar divided by category with the parts under it, each with its category below its description.
  - **Selection** in this list is a faint accent fill (`selectionFill`) with a bar at the row's leading edge, not the system's full-strength fill, so figures keep their own inks.
  - **Finding**: one search field, one Filter menu, and a token only for each filter that is on. Beside the menu are two shortcuts, to what waits for review and to Splits, only when there are any. Search and "to review" look through every month and say so in the header.
  - **Views**: List, Calendar, Months. Calendar is a month of squares under their weekdays (the first weekday comes from Settings): each day with entries shows its spending, or its money in when nothing was spent, and a track against the month's costliest day; today's number sits in an accent capsule; picking a day narrows the list to it and picking it again shows the month. Months has a row per month with its spending against the costliest month; pressing one opens it.
  - A day header keeps its place at the top while its day scrolls, so it sits on a solid `canvas` band as wide and tall as its row (`ledgerPinnedHeader`, on every list with sections: Accounts, Transfers and Search too). The next header pushes it out: macOS would leave it over the next one, half hidden, so `PinnedHeadingKeeper` draws it higher as the next one comes closer. After a long jump macOS can leave an old header at the top, and the keeper puts the right one back. A row shows a soft fill and its quick actions while the pointer is over it; the same actions are in its context menu. Read-only, the toolbar carries **Edit** and there is no bar under the list. The 320 pt inspector leads with the entry's icon tile, name and kind, then the amount as the panel's hero figure, then date, account, category, tags, labels, the refunds of a purchase (a split one too) or the purchase a refund pays back (each opens the other), note and provenance.
- **What the app notices**: suggestions come from the person's own entries, on the Mac, and change nothing until they answer. A category that others with the same name have sits as a chip in the category's place (✦ Groceries?), only while editing; pressing it files the entry, and the notice under the list takes that back. An entry like one written earlier (same amount, account, day and name; without two names to compare, two different categories tell them apart) carries the label "Twice?". The inspector gives the reason in words and the answers: "File under Groceries", "Keep Both", "Delete This One". "Keep Both" is remembered beside the ledger, and the app doesn't ask about that entry again. Every answer is also in the row's menu.
- **Budgets**: across the top, straight on the backdrop: what is left across every running budget (hero figure; "Over budget by" when spending has passed the allowance), spent of allowed, the day of the period, and one bar with a segment per budget in its palette colour and a marker for today. Budgets in different currencies are never added; the currency most budgets use leads. Under it, one card per budget: icon tile, name, what is left, spent of allowed with about how much a day is left, and a ring with the share used. When the budgets share one month and something has been spent in it, a Day by day card follows: a bar per day against a dashed line at an even daily share (named in a key under the chart), days over it in the warning colour, and the most that can be spent a day from here. Last, one suggestion: the costliest category without a budget, with a button that opens the form filled in.
- **Tags & Memos, Installments**: a card per row in a List. A tag shows its count, what its expenses add up to and a track of its share. Installments leads with what is left to pay (hero figure); each plan shows payments made, the next date, what is left and a ring.
- **Receipts**: the screen takes a dropped photo or PDF, and so does the drop zone in the transaction inspector while editing, which links the file to that entry. Every drop zone is also a button or has one beside it. A chosen receipt shows the photo, or the PDF's first page, and the entry it belongs to; its checksum is not a person's business and stays off the screen. While amounts are hidden, neither the picture nor its text is shown, because nothing can mask the prices in it.
- **Search**: one field that finds entries or answers a question ("How much did I spend on food last month?"). An answer shows how the question was read, the figure as the screen's hero on the backdrop, how it compares with the period before, then a month chart or the largest categories, then every entry it was added up from. The figure always comes from the ledger, never from a model: when the plain rules can't read a question, Apple's on-device model may reword it, and the screen says so. "Show text matches" goes back to an ordinary search.
- **Insights**: the period controls and the period's net (hero figure) sit on the backdrop with Money in, Spending and the closing balance beside them; the category, trend and statement cards follow. Moving the pointer over the trend chart shows that period's money in, spending and net. A review with an empty period before it says there is nothing to compare with, instead of a rise from zero.
- **Settings**: sections in the order people look for them: Privacy, Look, Dates and numbers (with a live example, and exchange rates, off by default), Weeks and months, Notifications, Support.
- **About**: the app mark, name, version, one sentence and the maker's credit straight on the backdrop, then two cards of links: Contact (GitHub, X, LinkedIn, website, report a problem; no email address) and This app (licence, source code). Each link row ends in an arrow because it opens the browser. It needs no ledger. The credit's heart is an SF Symbol in the palette's rose, never an emoji, and the credit appears only here and at the foot of the sidebar.
- **First launch**: one centred column: app mark, "Bring over your Money Manager history", a drop zone with **Choose backup…** (⇧⌘I), the three steps (Choose, Review, Approve), then quiet links (Start an empty ledger, Open a ledger…, Try sample data) and the privacy line.

## 6. Charts

Swift Charts. One question per chart, and every chart has an accessible table or summary.

- Net worth: 1.75 pt accent line, accent area fading from 20% to 0, hairline grid, right-side axis in lakh (₹4.5L), month labels below, a ringed point on the latest value.
- Cash flow: paired rounded bars per month, money in green, money out ink at 80%; past months at 35% / 22%.
- Spending: horizontal 4 pt bars in category colours, share as a percentage.
- No 3D, gauges, donuts with labels inside, decorative gradients or animated totals.

## 7. Accessibility

- **Colour guard**: only `LedgerTheme.swift` may define colours, and each token there carries its own Increase Contrast value (`themeColoursHaveIncreaseContrastValues`). Elsewhere, no hand-mixed colours and no `.opacity(` (`everyColourFollowsIncreaseContrast`); use a token such as `inkQuiet` or a swatch's `soft` instead.
- **Reduce Transparency**: every glass surface turns solid (`card` fill + hairline). System materials do this themselves; custom glass checks `accessibilityReduceTransparency`.
- **Increase Contrast**: dynamic colours switch to their high-contrast values; hairlines become 22–26%.
- **Reduce Motion**: crossfade or no transition (`MotionPolicy`).
- Colour is never the only signal: amounts carry + or −; over-budget rows say "over".
- Minimum target 28 × 28 pt. Every icon-only button has a label, help text and a keyboard path.
- VoiceOver: rows read payee, category, account, amount; charts expose a summary.

## 8. Keyboard

`⌘N` new transaction · `⇧⌘N` new ledger · `⌘O` open ledger · `⇧⌘I` import Money Manager backup · `⌘F` find (the field on Transactions, otherwise Search) · `⌥⌘F` filters · `⌥⌘I` inspector · `⌘Z` / `⇧⌘Z` undo, redo · Return edits the selected row · Space previews · Delete asks first. Every shortcut also exists in a menu.

## 9. Motion

80–140 ms for control feedback (filled buttons give to 97% while held), 160–220 ms for inspector and selection. Bars, rings and the net-worth chart settle to a new value in 350 ms without a bounce, and never animate on first appearance. All of it comes from `MotionPolicy`, which returns nothing under Reduce Motion. Native springs only where they explain spatial change. No perpetual animation, shimmer, parallax or animated money.

## 10. Content style

- Direct verbs: Import, Review, Approve, Back Up, Restore.
- Say the consequence: "Your backup file is only read, never changed."
- Plain words over system words: "money in", "spending", "saved", not "inflow", "debit", "delta".
- No hype words (seamless, effortless, smart, AI-powered). No blame ("This backup isn't supported yet", not "Invalid backup").

## 11. States

Every surface defines: no ledger (the welcome, saying why the picked screen is empty), empty ledger (what the screen is for and a button that makes the first one), no results (keep filters, offer reset), loading (name the phase), unavailable or damaged (disable edits, explain recovery), permission denied (re-select the file).

## 12. Never

- Glass behind tables or figures, or glass on glass.
- More than one accent, or accent used for decoration.
- Red for ordinary spending by default.
- Purple/blue neon gradients, blobs, glowing buttons, emoji as icons. The backdrop's colour field is the only gradient that is not a chart fill.
- Glass or a gradient as a card's fill.
- A hover fill on something that does nothing when clicked.
- A dashboard of identical statistic tiles.
- Hyphen-minus in amounts, Western grouping for rupees, unlabelled currency.
- A Money Manager clone or its branding.

## 13. Decision log

| Date | Decision | Rationale |
|---|---|---|
| 2026-08-20 | Quiet Financial Instrument, system typography | Native precision over fintech spectacle. |
| 2026-11-03 | Three concept directions (Double Rule, Strata, Contour) | Rejected by Prax as gimmicky; metaphors read as childish. |
| 2026-11-03 | Adopt the "Pro look" | Approved by Prax. Follows Apple's Liquid Glass guidance (glass on navigation), Linear's colour restraint and the figure treatment of Mercury and Stripe. |
| 2026-11-03 | Accent moves from mineral green to deep teal | Green is reserved for money in; the accent must not read as income. |
| 2026-11-03 | Spending in ink by default (`AmountColors.incomeGreen`) | Red only signals a problem. The old red-for-spending styles stay available in Settings. |
| 2026-11-03 | Rupees always use Indian grouping | ₹4,83,676.30 is how rupee figures are read, whatever the display locale. |
| 2026-11-03 | Text colours tuned to 4.5:1 (7:1 with Increase Contrast) | Review of #161: the quiet symbol and paise and the light-mode green fell below AA. |
| 2026-11-03 | Sidebar grouped into Money, Accounts, Organise and Ledger | The sixteen equal destinations read as a development inventory; grouping keeps every screen one click and one arrow key away. |
| 2026-11-03 | The backup's time zone starts at this Mac's zone | Import used to fail with "Choose the backup's source time zone" after the file was picked. The zone is shown on the welcome screen and in the review before anything is written. |
| 2026-12-24 | Backdrop colour field behind the glass | Prax judged the shipped look 2/10 ("generic school project"). The glass sidebar and toolbar sat on a flat canvas and read as grey boxes; Liquid Glass needs colour and content behind it. Glass itself stays on navigation only. |
| 2026-12-24 | Hero figure at 48 pt, off the card | Net worth at Large Title (26 pt) did not win the screen. |
| 2026-12-24 | Category palette turned up, dark surfaces deepened | The equal-lightness palette read as grey. Dark canvas `#121315` gives the colour field and cards more depth. |
| 2026-12-24 | Quiet and tertiary text given more contrast | The colour field lowers contrast where it is strongest. Dark `inkTertiary` and the quiet figure colours were raised so all text holds 4.5:1 over it, which set how strong the field may be. |
| 2026-12-24 | Hover feedback on controls | The Mac app had no pointer feedback of its own. |
| 2026-12-24 | Overview led by net worth across the top | One hero, an interactive chart and three columns below replace five equal cards. |
| 2026-12-24 | Sidebar cut to six open places, accounts and two folders | Eighteen equal rows plus the accounts read as an inventory. Search (⌘K) and Settings (⌘,) are pinned. |
| 2026-12-24 | Transactions totals float; Begin Editing moves to the toolbar | The list starts under the filters, and the read-only bar under it said one thing a toolbar button says better. |
| 2026-12-24 | Budgets and Insights lead with one hero figure on the backdrop | A list of rows gave no answer to "how am I doing"; one figure and one bar do. |
| 2026-12-24 | Budgets by the day, a suggested budget, and cards on Tags and Installments | These screens were mostly empty; they now answer a question from what the ledger already holds. |
| 2026-12-24 | About screen, opened by a credit line in the sidebar | Prax asked for "Made with ♥ by Prax" and a contact page. One screen covers both; it replaces the system About panel, so the app keeps its one window. |
| 2026-12-24 | Search answers questions; no chat screen | A question has one exact answer and the entries behind it. A chat would bury both and invite made-up figures. |
| 2026-12-26 | One Edit button, one form sheet, one kind of empty state | Four screens had their own bar with "Begin editing …", each form had its own buttons and only some answered Return and Escape. Doing the same thing the same way everywhere is most of what makes an app feel finished. |
| 2026-12-26 | Calendar is a month grid | The old one was a list of day chips whose totals covered the whole ledger. A calendar is read by its weekdays, and its figures belong to the month on show. |
| 2026-12-28 | Transactions rebuilt around a month and who was paid | Rows were named after their category, so a list read "Food, Food, Food" with the shop hidden in small print; numbered pages said nothing about when, and the floating totals covered rows. A month with its figure answers "how much so far", and each row says what it was. |
| 2026-12-28 | Three views, one Filter menu | Total was a list without days (now All time) and Note was a filter shown as a view (now in the Filter menu). Four "All …" menus showed when nothing was filtered. |
| 2026-12-28 | Transactions draws its own selection | The system fill is the person's accent colour at full strength, which can be any colour and shouts over figures. |
| 2027-01-01 | One colour per main category; green only for money in; slate for not filed | A colour was picked from the name alone, so Food and Entertainment shared one while others stood free, and a spending category could be the green of income. |
| 2027-01-01 | The sidebar draws its own selection | The system fill is the colour chosen in System Settings, blue for most people: a second, louder accent beside the app's teal. |
| 2027-01-01 | A figure leads to its entries | An account, a search result, a budget and the rows of Overview looked like the way to their entries and did nothing. Each now opens Transactions, filtered or with the entry selected. A category's entries include its subcategories', as its figures do. |
