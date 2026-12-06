/**
 * lib/face-crop-mask.ts — the server-side pixelation every face crop goes
 * through before it leaves the server (secure-crop-route.test.ts covers the
 * route; this covers the mask on its own, with real sharp).
 */
import sharp from "sharp";
import { FACE_MASK_GRID, FaceMaskError, maskGridSize, pixelateFaceCrop } from "@/lib/face-crop-mask";

async function noise(width: number, height: number, format: "jpeg" | "png" = "jpeg"): Promise<Uint8Array> {
  const px = Buffer.alloc(width * height * 3);
  let x = 99;
  for (let i = 0; i < px.length; i++) {
    x = (x * 1664525 + 1013904223) >>> 0;
    px[i] = x >>> 24;
  }
  const img = sharp(px, { raw: { width, height, channels: 3 } });
  return new Uint8Array(await (format === "png" ? img.png() : img.jpeg({ quality: 95 })).toBuffer());
}

/** Distinct colours along the centre row and column of the decoded image. */
async function distinctRuns(bytes: Uint8Array): Promise<{ width: number; height: number; cols: number; rows: number }> {
  const { data, info } = await sharp(bytes).removeAlpha().raw().toBuffer({ resolveWithObject: true });
  const { width, height, channels } = info;
  const at = (x: number, y: number) => data[(y * width + x) * channels];
  // Count colour changes bigger than JPEG noise along each axis.
  let cols = 1;
  for (let x = 1; x < width; x++) if (Math.abs(at(x, height >> 1) - at(x - 1, height >> 1)) > 12) cols++;
  let rows = 1;
  for (let y = 1; y < height; y++) if (Math.abs(at(width >> 1, y) - at(width >> 1, y - 1)) > 12) rows++;
  return { width, height, cols, rows };
}

describe("maskGridSize", () => {
  it("puts FACE_MASK_GRID cells on the long side and keeps the aspect ratio", () => {
    expect(maskGridSize(112, 112)).toEqual({ cols: FACE_MASK_GRID, rows: FACE_MASK_GRID });
    expect(maskGridSize(200, 100)).toEqual({ cols: 8, rows: 4 });
    expect(maskGridSize(30, 120)).toEqual({ cols: 2, rows: 8 });
  });

  it("never asks for more cells than pixels, nor fewer than one", () => {
    expect(maskGridSize(4, 3)).toEqual({ cols: 4, rows: 3 });
    expect(maskGridSize(400, 2)).toEqual({ cols: 8, rows: 1 });
  });
});

describe("pixelateFaceCrop", () => {
  it("keeps the size and leaves at most a grid of flat cells", async () => {
    const out = await pixelateFaceCrop(await noise(100, 60));
    const runs = await distinctRuns(out);
    expect(runs.width).toBe(100);
    expect(runs.height).toBe(60);
    // 8 × 5 cells: at most that many colour runs per axis (fewer when two
    // neighbouring cells happen to average to the same colour).
    expect(runs.cols).toBeLessThanOrEqual(8);
    expect(runs.rows).toBeLessThanOrEqual(5);
  });

  it("accepts PNG input and answers JPEG", async () => {
    const out = await pixelateFaceCrop(await noise(48, 48, "png"));
    expect((await sharp(out).metadata()).format).toBe("jpeg");
  });

  it("drops metadata from the source", async () => {
    const src = await sharp(await noise(32, 32))
      .withExif({ IFD0: { Copyright: "camera-7 serial 0042" } })
      .jpeg()
      .toBuffer();
    const meta = await sharp(await pixelateFaceCrop(src)).metadata();
    expect(meta.exif).toBeUndefined();
  });

  it("throws FaceMaskError on empty or undecodable input", async () => {
    await expect(pixelateFaceCrop(new Uint8Array())).rejects.toBeInstanceOf(FaceMaskError);
    await expect(pixelateFaceCrop(new Uint8Array([1, 2, 3, 4]))).rejects.toBeInstanceOf(FaceMaskError);
  });
});
