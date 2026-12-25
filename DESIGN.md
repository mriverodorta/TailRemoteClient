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

<!-- impeccable:design-map -->
Name: TailRemote Client
Colors: primary: blue #075bda; secondary: reachable #31dd85; neutral: ink #0b1938; primary: blue-hover #034cba; neutral: text #384961; neutral: paper #f9fcff; neutral: rule #d9e1ef (+6 more in the sidecar)
Fonts: Manrope (display, headline, title, summary); -apple-system (body)
Type sizes: display clamp(3.25rem,6.55vw,5.35rem), headline clamp(2.15rem,4vw,3.4rem), title 1.32rem, body 17px, summary 1.15rem
Spacing: icon-gap 10px, row-gap 14px, column-gap 8%, section clamp(65px,8vw,110px)
Radius: row 12px, window 19px, toolbar 40px, download 50px
North Star: "One Mac desktop"
Don't:
- Don't present example computers or readings as live data.
- Don't hide feature descriptions behind the interactive tour.
Do:
- Do keep the verification link next to the Mac requirements.
- Do use a visible 3px focus outline with a 4px offset.
Components (11): Navigation, Download, Viewer, Toolbar, Disclosures, Mac download, Setup download, Computer row, Session toolbar, Display preview, Feature disclosure
Full: .impeccable/design-full.md (read a section when you need its detail)
