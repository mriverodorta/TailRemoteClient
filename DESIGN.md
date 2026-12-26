---
name: TailRove
description: A Mac download page with a narrated tour and a searchable guide to the native viewer.
colors:
  rose: "#a21e50"
  download: "#aa214f"
  download-dark: "#ba2655"
  rose-hover: "#872046"
  tour: "#981941"
  tour-dark: "#ffc591"
  controls: "#2b1831"
  chapters: "#23152f"
  sky: "#fffaf5"
  horizon: "#ffe1cc"
  ridge: "#ffa981"
  sky-dark: "#190f25"
  horizon-dark: "#422039"
  ridge-dark: "#762449"
  paper-dark: "#1a1122"
  link-dark: "#ffb675"
  release-link: "#ffb679"
  release-text: "#ecd7dc"
  setup-link: "#ffbd84"
  setup-text: "#f5dfe3"
  command: "#0e0818"
  key-dark: "#321c3d"
  key-light: "#51354f"
  key-action: "#c72e57"
  key-action-dark: "#922147"
  ink: "#24152e"
  text: "#544456"
  paper: "#fffdf9"
  rule: "#e9d5d7"
  midnight: "#180f28"
  frost: "#ffe4c7"
  frost-hover: "#ffc493"
  deep-rose: "#6a1936"
  white: "#ffffff"
  reachable: "#31dd85"
  offline: "#9aa3b3"
typography:
  display:
    fontFamily: "Manrope, -apple-system, system-ui, sans-serif"
    fontSize: "clamp(3.2rem,5.25vw,4.6rem)"
    fontWeight: 700
    lineHeight: 1.12
    letterSpacing: "-.04em"
  headline:
    fontFamily: "Manrope, -apple-system, system-ui, sans-serif"
    fontSize: "clamp(36px,3.5vw,52px)"
    fontWeight: 700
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
  keycap: ".56em"
  poster: "14px"
  navigation: "28px"
  window: "22px"
  toolbar: "40px"
  download: "50px"
spacing:
  icon-gap: "10px"
  row-gap: "14px"
  column-gap: "7%"
  section: "clamp(64px,7vw,104px)"
components:
  download:
    backgroundColor: "{colors.download}"
    textColor: "{colors.white}"
    rounded: "{rounded.download}"
    padding: "10px 23px"
  download-hover:
    backgroundColor: "{colors.rose-hover}"
  download-inverse:
    backgroundColor: "{colors.frost}"
    textColor: "{colors.deep-rose}"
    rounded: "{rounded.download}"
    padding: "10px 23px"
  download-inverse-hover:
    backgroundColor: "{colors.frost-hover}"
  navigation:
    textColor: "{colors.ink}"
    padding: "9px 18px"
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

# Design System: TailRove

<!-- impeccable:design-map -->
Name: TailRove
Colors: primary: rose #a21e50; secondary: reachable #31dd85; neutral: ink #24152e; primary: rose-hover #872046; neutral: text #544456; neutral: paper #fffdf9; neutral: rule #e9d5d7 (+6 more in the sidecar)
Fonts: Manrope (display, headline, title, summary); -apple-system (body)
Type sizes: display clamp(3.2rem,5.25vw,4.6rem), headline clamp(36px,3.5vw,52px), title 1.32rem, body 17px, summary 1.15rem
Spacing: icon-gap 10px, row-gap 14px, column-gap 7%, section clamp(64px,7vw,104px)
Radius: row 12px, keycap .56em, poster 14px, navigation 28px, window 22px, toolbar 40px, download 50px
North Star: "One Mac desktop"
Don't:
- Don't present example computers or readings as live data.
- Don't hide feature descriptions behind the interactive tour.
Do:
- Do keep the verification link next to the Mac requirements.
- Do use a visible 3px focus outline with a 4px offset.
Components (11): Navigation, Download, Viewer, Toolbar, Disclosures, Mac download, Setup download, Computer row, Session toolbar, Display preview, Feature disclosure
Full: .impeccable/design-full.md (read a section when you need its detail)

## Product tour and tutorials

Use the two transparent display renders from the TailRove studio. Place Alpine on the left and Sunset on the right. Each image occupies half the same row above the folded ribbons. Preserve the transparent space around the displays and the round sun within each photo.

Place the primary download and a single outlined tour action side by side. Keep requirements and verification together below them. Expand the film in place of the illustration and preserve its position when visitors open a guide. Show the download in the floating navigation after the primary action scrolls out of sight. Leave clearance for the navigation above sticky headings and linked content.

Lead the release section with the name change. Show upgrade instructions for both old and new versions. Reserve disclosure controls for common questions.

Introduce the displays 120 ms apart. Reveal the app mark and name once as they enter view. Keep motion optional, including the tour transition and FAQ expansion. Use an opaque navigation surface when reduced transparency is requested.

Pair a searchable list of 25 tasks with a single lesson player. Show the selected steps and poster together. Load video only on request. Keep captions and controls below the picture. Pause offscreen and respect reduced motion. The written instructions remain available without video or JavaScript. On compact screens, stack the list below the steps and offer a jump to search.

Use the system appearance for the page. In dark mode use #1a1122 for the reading surface, #fff7ef for headings, #e8ced7 for body text and #ffb675 for links. Keep the setup and release sections in the landscape’s midnight plum in both appearances.

## Homepage behavior

Use the paired displays to size the landscape. Keep the rear folds stationary relative to the artwork. Only the foreground moves with scrolling, by at most 12px. Disable this movement and the 220ms poster crossfade with Reduce Motion.

Keep the tour’s chapter menu, guide link and close action together below the timeline. Use the video poster during loading and keep retry actions within reach. On compact screens, place tutorial play controls below the poster. Use the paper color on the rose hover surface for contrast in both appearances.

Rank exact titles and shortcut aliases above incidental transcript matches. Show completion only after playback ends. Keep watched IDs in the browser and offer a reset. Never require storage for playback.

Name the server beside the download and identify the Mac for each setup step. Repeat the version, architecture, system requirement and download size at the end of the page. Use the 1200 × 630 paired-display composition for link previews.
