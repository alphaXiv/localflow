from pathlib import Path

files = [defines["app"]]
symlinks = {"Applications": "/Applications"}
window_rect = ((200, 140), (640, 400))
icon_locations = {"LocalFlow.app": (170, 200), "Applications": (470, 200)}
icon_size = 128
text_size = 13
artwork = Path("Docs/disk-image.png").resolve()
background = str(artwork) if artwork.is_file() else "#e6e8ec"
