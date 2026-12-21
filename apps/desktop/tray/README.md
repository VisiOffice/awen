# Tray icons

The official Awen mark from `assets/brand/awen-icon.svg`, rendered at 32×32 for the system tray / menu bar.
`awen-tray-unread-32.png` adds the red unread badge (with a midnight ring) at the top right.

Regenerate after a brand change:

```bash
rsvg-convert -w 32 -h 32 assets/brand/awen-icon.svg -o apps/desktop/tray/awen-tray-32.png
magick apps/desktop/tray/awen-tray-32.png \( -size 32x32 xc:none \
  -fill '#111623' -draw 'circle 25.5,6.5 25.5,0' \
  -fill '#EF4444' -draw 'circle 25.5,6.5 25.5,1.5' \) \
  -composite apps/desktop/tray/awen-tray-unread-32.png
```
