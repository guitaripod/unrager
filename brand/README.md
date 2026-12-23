# The unrager icon

A post that starts out shouting and ends up calm: the spikes of a comic-book shout on the left, a plain speech bubble on the right, red cooling to blue between them.

`geometry.py` holds the shape and its colours. `make.py` draws every file from it (needs `uv` and `rsvg-convert`, about 15 seconds):

```sh
./brand/make.py
```

| File | Where it shows |
|---|---|
| `browser/extension/icons/*.png` | the browser toolbar, the popup and the extensions page |
| `ios/Unrager/Resources/AppIcon.icon` | the iPhone and iPad app, with dark, tinted and clear appearances |
| `site/public/icon.svg`, `apple-touch-icon.png` | unrager.com |
| `assets/logo.png` | the README and the release video |
| `brand/out/icon-1024.png` | a full-bleed square for videos and posts |

Small sizes are drawn, not shrunk: 32 px has five spikes instead of seven and heavier lines, and 16 px drops the lines. After a change run `site/og/render.py` and `site/og/assets.py`, which photograph the site's pages for the share card and the README, and copy `site/public/icon.svg` and `assets/logo.png` to midgarcorp.cc (`public/unrager-mark.svg` and `public/unrager-icon.webp`).

To see the iOS appearances, run the `ictool` inside Xcode's Icon Composer.app on the `.icon` with `--export-image --platform iOS --rendition Dark` (or `Default`, `TintedLight`, `TintedDark`, `ClearLight`, `ClearDark`).
