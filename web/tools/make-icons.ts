// Rasterize the app icon (same shapes as public/icon.svg) to the PNGs
// Android needs for installing the PWA.  No dependencies: run with
//   bun web/tools/make-icons.ts
import { deflateSync } from "node:zlib";
import { join } from "node:path";

const BG = [0x14, 0x17, 0x1c], FG = [0xf2, 0xb3, 0x3d];

function roundRect(x: number, y: number, x0: number, y0: number, x1: number, y1: number, r: number) {
  if (x < x0 || x > x1 || y < y0 || y > y1) return false;
  const cx = Math.min(Math.max(x, x0 + r), x1 - r), cy = Math.min(Math.max(y, y0 + r), y1 - r);
  return (x - cx) ** 2 + (y - cy) ** 2 <= r * r;
}
function triangle(x: number, y: number, [ax, ay]: number[], [bx, by]: number[], [cx, cy]: number[]) {
  const s = (px: number, py: number, qx: number, qy: number, rx: number, ry: number) =>
    (px - rx) * (qy - ry) - (qx - rx) * (py - ry);
  const d1 = s(x, y, ax, ay, bx, by), d2 = s(x, y, bx, by, cx, cy), d3 = s(x, y, cx, cy, ax, ay);
  return !((d1 < 0 || d2 < 0 || d3 < 0) && (d1 > 0 || d2 > 0 || d3 > 0));
}
/** Colour at (x, y) in the 64x64 design space, or null for transparent. */
function shade(x: number, y: number, full: boolean): number[] | null {
  const dot = [23, 32, 41].some((cx) => (x - cx) ** 2 + (y - 30) ** 2 <= 3.2 ** 2);
  const bubble = roundRect(x, y, 10, 16, 54, 44, 4) || triangle(x, y, [20, 43], [30, 43], [20, 52]);
  if (bubble && !dot) return FG;
  return full || roundRect(x, y, 0, 0, 64, 64, 14) ? BG : null;
}

function crc32(buf: Uint8Array) {
  let c = ~0;
  for (const b of buf) {
    c ^= b;
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return ~c >>> 0;
}
function chunk(type: string, data: Uint8Array) {
  const out = new Uint8Array(12 + data.length);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, data.length);
  out.set(new TextEncoder().encode(type), 4);
  out.set(data, 8);
  dv.setUint32(8 + data.length, crc32(out.subarray(4, 8 + data.length)));
  return out;
}
function png(size: number, full: boolean) {
  const ss = 4, raw = new Uint8Array(size * (size * 4 + 1));
  for (let y = 0; y < size; y++) {
    raw[y * (size * 4 + 1)] = 0;
    for (let x = 0; x < size; x++) {
      let r = 0, g = 0, b = 0, a = 0;
      for (let sy = 0; sy < ss; sy++) for (let sx = 0; sx < ss; sx++) {
        const c = shade(((x + (sx + 0.5) / ss) / size) * 64, ((y + (sy + 0.5) / ss) / size) * 64, full);
        if (c) { r += c[0]; g += c[1]; b += c[2]; a++; }
      }
      const o = y * (size * 4 + 1) + 1 + x * 4;
      raw[o] = a ? r / a : 0; raw[o + 1] = a ? g / a : 0; raw[o + 2] = a ? b / a : 0;
      raw[o + 3] = (a / (ss * ss)) * 255;
    }
  }
  const ihdr = new Uint8Array(13);
  const dv = new DataView(ihdr.buffer);
  dv.setUint32(0, size); dv.setUint32(4, size);
  ihdr.set([8, 6, 0, 0, 0], 8);
  const parts = [new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", ihdr),
                 chunk("IDAT", deflateSync(raw)), chunk("IEND", new Uint8Array())];
  return Buffer.concat(parts);
}

const out = join(import.meta.dir, "..", "public");
// Full-bleed squares, so they also work as maskable icons.
await Bun.write(join(out, "icon-192.png"), png(192, true));
await Bun.write(join(out, "icon-512.png"), png(512, true));
console.log("wrote icon-192.png and icon-512.png");
