# Color themes for Recall's window

**Settings > Theme** offers eleven looks for the Search, Timeline and Settings window. **Clear**, the look from before, stays the default and still follows the Mac's light or dark mode.

- The other ten cover the window completely, so text looks the same over any wallpaper. Each one is always light or always dark, whatever the Mac uses.
- The glass is a still picture that the processor draws when the window opens, changes size or gets another theme. Nothing moves, and the picture goes when the window closes. Apple's own glass needs macOS 26, and drawing with Metal held about 190 MB while it worked and left 19 MB behind in a small test program.
- Under Recall's own text colors the glass stays calm enough for a contrast of at least 4.5 to 1, also under one faint layer such as a chip. The full colors show only in the outer 12 points, so Settings and an opened moment stop scrolling above the bottom edge there. Recall writes the hints in its two search fields itself, in the color of its small text, because macOS 15 and 26 ignore a color for them. A hint goes away with the first letter, also while an input method such as Japanese is still composing. Nobody has tried that with a real input method yet, or listened to the fields with VoiceOver. The example website in Never Recorded keeps macOS's gray, which is fainter in a theme. Words found by a search get a stronger yellow and dark letters. macOS draws switches, sliders, text fields, pickers and menus itself, in its light or dark look. Switches and sliders take a color of the theme, pickers and most menus take its text color where macOS allows it, which macOS 15 doesn't for pickers. A theme draws ordinary buttons itself: main ones white on a dark color, Delete buttons in its red, the others in its text color. Buttons that are turned off lose their fill but stay readable; icons that are turned off get fainter.
- The picture takes at most 6 MB. While the window is being resized, the old and the new one exist together for a moment, up to about 15 MB with the working memory.
- With Reduce Transparency or Increase Contrast on, a theme is one plain color with a stronger border.
- **Follow the day** goes by the Mac's clock: Sunrise from 5 AM, Sky from 9 AM, Golden hour from 4 PM, Dusk from 7 PM and Night from 9 PM. It doesn't use a location. Picking a theme turns it off.
- The choice is saved in the app's preferences, not in the history or `config.json`.
- Not seen on macOS 14 and 15. Recall can't be built on macOS 14, and nobody has tried a test build from a newer Mac on it.

See WindowThemeTests.
