# Ledger Atlas brand

![Ledger Atlas brand sheet](brand-sheet.png)

Source for the sheet: [`brand-sheet.html`](brand-sheet.html). Assets live in [`Assets/Brand`](../../Assets/Brand).

## Name

- Always **Ledger Atlas**: two words, both capitalised, never "LedgerAtlas", "Ledger-Atlas" or "LA".
- A ledger is the exact record. An atlas is the map of the whole. The product keeps both.
- In running text the name needs no ™ or styling. Don't put the name inside the icon.

## The mark

A ledger opened along the axis of a globe. The solid half is the book's cover. The pages fan out from the spine, and because each page edge runs from pole to pole, the edges are also meridians: lines of longitude. The axis tilts 23.4°, like the Earth's. In the app icon, one page is amber: **today's entry, in its place in the whole**. There's no chart line, no coin, no arrow. The mark promises precision and orientation, not growth.

| File | Use |
| --- | --- |
| [`Assets/AppIcon.icon`](../../Assets/AppIcon.icon) | **The app icon.** An Icon Composer document with four glass layers. macOS draws the highlights, shadows and every appearance from it. |
| `ledger-atlas-app-icon.svg`, `-dark.svg` | The icon drawn flat, for web pages and documents that can't use Liquid Glass. |
| `ledger-atlas-app-icon-512.png`, `-1024.png`, `-dark-1024.png` | The icon as Apple's renderer draws it. |
| `ledger-atlas-mark.svg` | One-colour mark for the welcome screen and docs. Safe to tint. |
| `ledger-atlas-menu-icon.svg` | Menu bar template image: black on transparent, so macOS tints it. One page fewer, so it stays clear at 16 pt. |
| `ledger-atlas-wordmark.svg`, `-dark.svg` | Mark plus name, for light and dark grounds. |

**Clear space.** Leave space equal to ¼ of the mark's width on every side. The wordmark's gap between mark and name is fixed. Don't change it.

**Minimum size.** App icon: 16 px. Mark: 14 pt on screen, 6 mm in print. Wordmark: 96 px wide.

**Changing the app icon.** Edit `Assets/AppIcon.icon` in Icon Composer (it comes with Xcode) or edit its `icon.json` and SVG layers by hand. Groups are listed front to back: Cover, Today, Pages. Every layer has a default, a dark and a mono colour; macOS makes the tinted and clear appearances from the mono one, so keep the four mono greys clearly apart. Don't draw shadows, highlights or blurs into the layers. Then run `./scripts/render-app-icon.sh out/` on a Mac to see all six appearances down to 16 px. The DMG workflow uploads the same renders whenever all of them succeed. For macOS 15, which has no Liquid Glass, Xcode makes flat images from the same file.

## Colour

| Role | Light | Dark |
| --- | --- | --- |
| Window | `#fbfbfa` | `#1c1c1e` |
| Text | `#1d1d1f` | `#f5f5f7` |
| Accent, Atlas teal (the only accent) | `#0a7c86` | `#4fc3ce` |
| Money in | `#1f8a55` | `#4cc985` |
| Over budget | `#c2412d` | `#ff7a66` |
| Icon field (gradient, icon only) | `#22b8c1` → `#044a56` | `#1b2428` → `#090c0e` |
| Icon cover (icon only) | `#ffffff` → `#d8f4f4` | `#eafeff` → `#8ce6ec` |
| Icon amber page (icon only) | `#ffd27a` → `#ff9d33` | same |

Green and red only ever mean money in and over budget. They're never decoration.

## Typography

- **SF Pro** (the system font) everywhere. Use **SF Pro Display** at 20 pt and above, and SF Pro Text below.
- Numbers are the hero. Always use **tabular figures** (`.monospacedDigit()` in SwiftUI) so columns line up and totals don't jitter.
- Wordmark: SF Pro Display Semibold (600), tracking −0.02 em.
- Use weights 400, 500 and 600. Don't use bold for emphasis in body text.

## Voice

- **Plain.** Say "You spent $318 on groceries", not "Your grocery expenditure trended upward".
- **Exact.** Give real numbers, dates and sources. Never round without saying so.
- **Calm.** Don't use exclamation marks, alarms or streaks. Over budget is a fact, not an emergency.
- **Private.** Your data stays on your Mac, and we say so whenever it matters.

## Do / don't

| Do | Don't |
| --- | --- |
| Use the mark in one colour: ink, teal or white | Recolour the pages in green or red |
| Keep glass for the floating sidebar and toolbar | Put the icon's glass effect behind content |
| Let macOS draw the glass from `AppIcon.icon` | Ship a flat picture as the app icon |
| Let numbers lead, in tabular figures | Add charts, coins or arrows to the mark |
| Keep the 23.4° tilt and give the mark its clear space | Put the name or any text inside the app icon |
| Use the menu template as-is | Add colour to the menu bar icon |
