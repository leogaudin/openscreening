# The window of the disk image, for dmgbuild: the app on the left, Applications on the right.
app = defines["app"]
background = defines["background"]
format = "ULFO"
files = [app]
symlinks = {"Applications": "/Applications"}
# No hide_extensions: it writes on the app, which breaks its signature.
icon_locations = {"OpenScreening.app": (170, 190), "Applications": (470, 190)}
window_rect = ((200, 200), (640, 400))
icon_size = 112
text_size = 13
