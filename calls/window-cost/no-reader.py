import pathlib, sys
place = pathlib.Path(sys.argv[1]) / "Sources/RecallApp/SettingsWindow.swift"
text = place.read_text()
old = "GeometryReader { place in sidebar(height: place.size.height) }"
if text.count(old) != 1:
    sys.exit("The sidebar's GeometryReader isn't there exactly once.")
place.write_text(text.replace(old, "sidebar(height: PanelPlaces.size.height)"))
