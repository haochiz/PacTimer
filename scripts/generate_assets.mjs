import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";

const ROOT = path.resolve(import.meta.dirname, "..");
const RES_DIR = path.join(ROOT, "resources");
fs.mkdirSync(RES_DIR, { recursive: true });

// --- Minimal zero-dependency RGBA PNG encoder ---
function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const typeBuf = Buffer.from(type, "ascii");
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
  return Buffer.concat([len, typeBuf, data, crcBuf]);
}

function encodePNG(width, height, rgba) {
  const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;
  ihdr[9] = 6;
  const stride = width * 4;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    raw[y * (stride + 1)] = 0;
    rgba.copy(raw, y * (stride + 1) + 1, y * stride, (y + 1) * stride);
  }
  const idat = zlib.deflateSync(raw, { level: 9 });
  return Buffer.concat([
    sig,
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", idat),
    pngChunk("IEND", Buffer.alloc(0)),
  ]);
}

function savePNG(filePath, width, height, rgba) {
  fs.writeFileSync(filePath, encodePNG(width, height, rgba));
}

const C = {
  TRANSPARENT: [0, 0, 0, 0],
  BLACK: [0, 0, 0, 255],
  WHITE: [255, 255, 255, 255],
  RED: [255, 0, 0, 255],
  GREEN: [0, 255, 0, 255],
};

function renderGrid(rows, palette, scale = 2) {
  const h = rows.length;
  const w = rows[0].length;
  const outW = w * scale;
  const outH = h * scale;
  const rgba = Buffer.alloc(outW * outH * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const col = palette[rows[y][x]] || C.TRANSPARENT;
      for (let dy = 0; dy < scale; dy++) {
        for (let dx = 0; dx < scale; dx++) {
          const idx = ((y * scale + dy) * outW + (x * scale + dx)) * 4;
          rgba[idx] = col[0];
          rgba[idx + 1] = col[1];
          rgba[idx + 2] = col[2];
          rgba[idx + 3] = col[3];
        }
      }
    }
  }
  return { width: outW, height: outH, rgba };
}

// Classic arcade Pac-Man twin cherry (10x10)
const CHERRY_GRID = [
  "......GG..",
  "....GG.G..",
  "...G...G..",
  "..G....G..",
  ".RRR....G.",
  "RRWRR..RRR",
  "RRRRR.RRWR",
  "RRRRR.RRRR",
  ".RRR..RRRR",
  ".......RR.",
];

// Complication icon: 20x20 transparent cherry
{
  const img = renderGrid(
    CHERRY_GRID,
    { ".": C.TRANSPARENT, G: C.GREEN, R: C.RED, W: C.WHITE },
    2
  );
  savePNG(path.join(RES_DIR, "cherry_icon.png"), img.width, img.height, img.rgba);
}

// Launcher icon: 40x40 cherry centered on black background
{
  const cherry = renderGrid(
    CHERRY_GRID,
    { ".": C.BLACK, G: C.GREEN, R: C.RED, W: C.WHITE },
    3
  ); // 30x30
  const icon = Buffer.alloc(40 * 40 * 4);
  for (let i = 0; i < 40 * 40; i++) icon[i * 4 + 3] = 255;
  const ox = Math.floor((40 - cherry.width) / 2);
  const oy = Math.floor((40 - cherry.height) / 2);
  for (let y = 0; y < cherry.height; y++) {
    for (let x = 0; x < cherry.width; x++) {
      const src = (y * cherry.width + x) * 4;
      const dst = ((y + oy) * 40 + (x + ox)) * 4;
      icon[dst] = cherry.rgba[src];
      icon[dst + 1] = cherry.rgba[src + 1];
      icon[dst + 2] = cherry.rgba[src + 2];
      icon[dst + 3] = cherry.rgba[src + 3];
    }
  }
  savePNG(path.join(RES_DIR, "icon.png"), 40, 40, icon);
}

console.log("Generated PacTimer icon.png and cherry_icon.png.");
