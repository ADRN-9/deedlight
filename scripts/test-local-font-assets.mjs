import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";

const manifest = JSON.parse(readFileSync(new URL("../app/fonts/manifest.json", import.meta.url), "utf8"));

test("local font files match the reviewed WOFF2 digests and bounded sizes", () => {
  assert.deepEqual(manifest.fonts.map((font) => font.family), ["Fraunces", "Manrope"]);
  for (const font of manifest.fonts) {
    const bytes = readFileSync(new URL("../app/fonts/" + font.file, import.meta.url));
    assert.equal(bytes.toString("ascii", 0, 4), "wOF2");
    assert.equal(bytes.readUInt32BE(8), bytes.length);
    assert.equal(bytes.length, font.byteLength);
    assert.ok(bytes.length < 512 * 1024);
    assert.equal(createHash("sha256").update(bytes).digest("hex"), font.sha256);
    assert.equal(font.subset, "latin");
    assert.equal(new URL(font.source).hostname, "fonts.gstatic.com");
  }
});

test("layout uses local files with the existing CSS variables and variable weights", () => {
  const layout = readFileSync(new URL("../app/layout.tsx", import.meta.url), "utf8");
  assert.match(layout, /from "next\/font\/local"/);
  assert.doesNotMatch(layout, /next\/font\/google/);
  for (const font of manifest.fonts) {
    assert.ok(layout.includes('src: "./fonts/' + font.file + '"'));
    assert.ok(layout.includes('weight: "' + font.weight + '"'));
  }
  assert.match(layout, /variable: "--font-heading"/);
  assert.match(layout, /variable: "--font-body"/);
  assert.equal((layout.match(/display: "swap"/g) ?? []).length, 2);
});

test("both upstream copyright notices and the OFL are included in public assets", () => {
  const license = readFileSync(new URL("../public/fonts/OFL.txt", import.meta.url), "utf8");
  assert.match(license, /Copyright 2018 The Fraunces Project Authors/);
  assert.match(license, /Copyright 2018 The Manrope Project Authors/);
  assert.match(license, /SIL OPEN FONT LICENSE Version 1\.1/);
  assert.match(license, /PERMISSION & CONDITIONS/);
  assert.match(license, /DISCLAIMER/);
});
