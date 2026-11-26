Icon sources. Regenerate after editing the SVGs:

```bash
rsvg-convert -h 144 Resources/IconSource/MenuIcon.svg -o Resources/MenuIcon.png
mkdir -p /tmp/AppIcon.iconset && for n in 16 32 128 256 512; do
  rsvg-convert -w $n Resources/IconSource/AppIcon.svg -o /tmp/AppIcon.iconset/icon_${n}x${n}.png
  rsvg-convert -w $((n*2)) Resources/IconSource/AppIcon.svg -o /tmp/AppIcon.iconset/icon_${n}x${n}@2x.png
done && iconutil -c icns /tmp/AppIcon.iconset -o Resources/AppIcon.icns
```
