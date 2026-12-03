# Locally packaged fonts

These are unmodified Google Fonts WOFF2 downloads, not mocked fonts. Their source
URLs, byte counts, SHA-256 digests and pinned upstream license sources are recorded
in `manifest.json`. Both copyright notices and the SIL Open Font License 1.1 are
served at `/fonts/OFL.txt`.

`next/font/local` removes Google Fonts requests from application builds. The
configured Latin coverage, weight ranges, `display: swap` and existing heading/body
CSS variables are retained. These files contain **Latin glyphs only**; other scripts
use fallback fonts rather than Google's additional on-demand subset downloads.
Additional language coverage and browser typography/visual acceptance require
explicit review; an offline build alone is not visual acceptance.

Run `node --test scripts/test-local-font-assets.mjs` to check asset integrity and
the local-font contract. Update the manifest and review the license whenever an
asset is intentionally replaced.
