---
name: TailRemote Client
description: A Mac download page with an interactive tour of the native viewer.
colors:
  blue: "#075bda"
  blue-hover: "#034cba"
  ink: "#0b1938"
  text: "#384961"
  paper: "#f9fcff"
  rule: "#d9e1ef"
  midnight: "#0b1646"
  frost: "#e4f2ff"
  frost-hover: "#badaff"
  deep-blue: "#062979"
  white: "#ffffff"
  reachable: "#31dd85"
  offline: "#9aa3b3"
typography:
  display:
    fontFamily: "Manrope, -apple-system, system-ui, sans-serif"
    fontSize: "clamp(3.25rem,6.55vw,5.35rem)"
    fontWeight: 800
    lineHeight: 1.12
    letterSpacing: "-.035em"
  headline:
    fontFamily: "Manrope, -apple-system, system-ui, sans-serif"
    fontSize: "clamp(2.15rem,4vw,3.4rem)"
    fontWeight: 800
    lineHeight: 1.12
    letterSpacing: "-.035em"
  title:
    fontFamily: "Manrope, -apple-system, system-ui, sans-serif"
    fontSize: "1.32rem"
    fontWeight: 800
    lineHeight: 1.12
    letterSpacing: "-.022em"
  body:
    fontFamily: "-apple-system, BlinkMacSystemFont, system-ui, sans-serif"
    fontSize: "17px"
    lineHeight: 1.55
  summary:
    fontFamily: "Manrope, -apple-system, system-ui, sans-serif"
    fontSize: "1.15rem"
    fontWeight: 750
    lineHeight: 1.32
    letterSpacing: "-.02em"
rounded:
  row: "12px"
  window: "19px"
  toolbar: "40px"
  download: "50px"
spacing:
  icon-gap: "10px"
  row-gap: "14px"
  column-gap: "8%"
  section: "clamp(65px,8vw,110px)"
components:
  download:
    backgroundColor: "{colors.blue}"
    textColor: "{colors.white}"
    rounded: "{rounded.download}"
    padding: "14px 27px"
  download-hover:
    backgroundColor: "{colors.blue-hover}"
  download-inverse:
    backgroundColor: "{colors.frost}"
    textColor: "{colors.deep-blue}"
    rounded: "{rounded.download}"
    padding: "14px 27px"
  download-inverse-hover:
    backgroundColor: "{colors.frost-hover}"
  navigation:
    textColor: "{colors.ink}"
    padding: "21px 0"
  computer:
    rounded: "{rounded.row}"
    padding: "13px 16px"
  toolbar:
    rounded: "{rounded.toolbar}"
    padding: "6px 12px"
  disclosure:
    typography: "{typography.summary}"
    padding: "21px 0"
---

# Design System: TailRemote Client

## Overview

**Creative North Star: "One Mac desktop"**

Layered blue mountains echo the app icon behind the download and viewer preview. The app icon, sidebar and floating toolbar make the tour recognizable to Mac users.

The window carries the detail. Outside it, wide margins and fine rules give the feature guide and installation steps room to breathe.

**Key Characteristics:**

- A single prominent Mac download with requirements close by
- Dark viewer controls over bright blue wallpaper
- Readable instructions with expandable details

## Colors

Use blue for actions and open topics. Pair white labels with blue on paper, then deep blue labels with frost on midnight. Use ink for headings, slate text for paragraphs and pale rules for separators.

**Computer status.** In the computer list, green means reachable. Gray means checking or offline.

## Typography

Set balanced headings in Manrope. Use system text for instructions and controls, tabular numerals for diagnostics and monospace for commands. Limit paragraphs to 70ch.

## Layout

Center navigation within 1140px, the viewer within 850px and reading sections within 1050px. Stack the feature, setup and FAQ columns at 960px. At 760px hide the sidebar and stack the companion features. At 560px wrap the navigation. At 365px simplify the computer rows.

## Elevation & Depth

Give the viewer the broadest shadow (`0 28px 56px -15px #05081175`). Use shorter shadows on the toolbar, diagnostics, download and keycaps. Keep the reading sections flat.

## Shapes

Clip the viewer at rounded corners. Use tighter corners for computer rows and capsules for the toolbar, tour selector and download.

## Components

- **Navigation** pairs the app icon and name with text links that turn blue on hover.
- **Download** pairs a downward arrow with “Download for Mac”. Darken the fill on hover and move down 1px on press.
- **Viewer** keeps Discover, Full screen and Diagnostics in one frame. Mark the selected view with a light fill and `aria-pressed`. Update the caption with the view.
- **Toolbar** shows the route and sample readings. Highlight the readings in blue when diagnostics open. Animate entry only when motion preferences allow it.
- **Disclosures** use a plus when closed and a minus when open. Turn the heading blue on hover and while open.

## Display preview

Open the interactive tour in Combined. Reuse the mountain artwork with a different tint for each numbered display. Keep those colors and numbers consistent when changing layouts. Separate Windows adds Mac window controls. Single isolates the selected screen. Preserve the text guide and download when JavaScript is unavailable.

## Do's and Don'ts

### Do:

- **Do** keep the verification link next to the Mac requirements.
- **Do** use a visible 3px focus outline with a 4px offset.

### Don't:

- **Don't** present example computers or readings as live data.
- **Don't** hide feature descriptions behind the interactive tour.
