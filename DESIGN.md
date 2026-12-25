---
name: TailRemote Client
description: A Mac download page with a narrated tour and a searchable guide to the native viewer.
colors:
  blue: "#075bda"
  download: "#0664d6"
  download-dark: "#0768d5"
  blue-hover: "#034cba"
  tour: "#075bba"
  tour-dark: "#a1d6ff"
  controls: "#091944"
  chapters: "#081737"
  sky: "#f9fbff"
  horizon: "#d3eeff"
  ridge: "#7dc5ff"
  sky-dark: "#090f1d"
  horizon-dark: "#183765"
  ridge-dark: "#214875"
  paper-dark: "#101622"
  link-dark: "#85c4ff"
  release-link: "#92d9ff"
  release-text: "#c6d3ee"
  setup-link: "#87daff"
  setup-text: "#d6e1fc"
  command: "#050e2d"
  key-dark: "#172952"
  key-light: "#304a85"
  key-action: "#2477ec"
  key-action-dark: "#1044bc"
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
    backgroundColor: "{colors.blue-hover}"
  download-inverse:
    backgroundColor: "{colors.frost}"
    textColor: "{colors.deep-blue}"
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

# Design System: TailRemote Client

<!-- impeccable:design-map -->
Name: TailRemote Client
Colors: primary: blue #075bda; secondary: reachable #31dd85; neutral: ink #0b1938; primary: blue-hover #034cba; neutral: text #384961; neutral: paper #f9fcff; neutral: rule #d9e1ef (+6 more in the sidecar)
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

Use the two transparent display renders from the original LaunchVideoStudio cover. Place Alpine on the left and Sunset on the right. Each image occupies half the same row above the mountain horizon. Preserve the outer glow of the sun and the transparent space around the displays.

Place the primary download and a single outlined tour action side by side. Keep requirements and verification together below them. Expand the film in place of the illustration and preserve its position when visitors open a guide. Show the download in the floating navigation after the primary action scrolls out of sight. Leave clearance for the navigation above sticky headings and linked content.

Lead the release section with “One keyboard. Two Macs.” and the shortcut keycaps. Show the three linked display features beside it. Reserve disclosure controls for common questions.

Introduce the displays 120 ms apart. Light the shortcut keys in order once when they enter view. Keep motion optional, including the tour transition and FAQ expansion. Use an opaque navigation surface when reduced transparency is requested.

Pair a searchable list of 25 tasks with a single lesson player. Show the selected steps and poster together. Load video only on request. Keep captions and controls below the picture. Pause offscreen and respect reduced motion. The written instructions remain available without video or JavaScript. On compact screens, stack the list below the steps and offer a jump to search.

Use the system appearance for the page. In dark mode use #101622 for the reading surface, #f5f8ff for headings, #c5d2e8 for body text and #85c4ff for links. Keep the setup and release sections in the landscape’s navy in both appearances.

## Homepage behavior

Use the paired displays to size the landscape. Keep the sun, glow and rear ridges stationary relative to the artwork. Only the foreground moves with scrolling, by at most 12px. Disable this movement and the 220ms poster crossfade with Reduce Motion.

Keep the tour’s chapter menu, guide link and close action together below the timeline. Use the video poster during loading and keep retry actions within reach. On compact screens, place tutorial play controls below the poster. Use the paper color on the blue hover surface for contrast in both appearances.

Rank exact titles and shortcut aliases above incidental transcript matches. Show completion only after playback ends. Keep watched IDs in the browser and offer a reset. Never require storage for playback.

Name the server beside the download and identify the Mac for each setup step. Repeat the version, architecture, system requirement and download size at the end of the page. Use the 1200 × 630 paired-display composition for link previews.
