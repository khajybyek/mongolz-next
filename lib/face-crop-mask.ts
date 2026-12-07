/**
 * Server-side mask for every face crop the browser can fetch outside an
 * approved reveal output (owner decision 2026-12-06).
 *
 * The thesis claim is that "the only path to an unmasked face of another
 * person is an approved reveal job". /api/faces/[id]/secure-crop used to hand
 * any admin the raw crop — decrypted from the sealed blob, or streamed plain
 * for legacy rows — so every gallery (/faces, /search, /reid, /review,
 * alerts, incidents, the playback timeline, the reveal picker, the approvals
 * queue, the wall) was a second, unapproved path. The crop is now pixelated
 * HERE, before a byte leaves the server; the unmasked pixels exist only in
 * this process's memory and in the approved reveal output.
 *
 * Method: shrink to FACE_MASK_GRID cells on the long side (area-averaging
 * downscale), then scale back to the original size with nearest-neighbour, so
 * each cell is one flat colour. At 8 cells a face keeps its rough position,
 * skin tone and silhouette — enough to pick a reveal target together with the
 * time and position shown next to it — but no identifying detail. The output
 * is re-encoded as JPEG without metadata (EXIF, ICC, XMP are dropped).
 *
 * Fail closed: any decode / encode failure throws FaceMaskError and the caller
 * answers with an error. There is no "could not mask, send the original" path.
 */
import sharp from "sharp";

/** Cells on the long side of the pixelated crop. */
export const FACE_MASK_GRID = 8;

/** Header value naming the mask, so a client (and a test) can tell what it got. */
export const FACE_MASK_HEADER = "X-Face-Mask";
export const FACE_MASK_NAME = `pixelate-${FACE_MASK_GRID}`;

/** Crops are small; anything larger than this is not a face crop. */
const MAX_INPUT_PIXELS = 4096 * 4096;

export class FaceMaskError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "FaceMaskError";
  }
}

/**
 * Small-grid size for a `width`×`height` image: FACE_MASK_GRID cells on the
 * long side, the short side scaled to keep the aspect ratio (at least one
 * cell, never more cells than pixels).
 */
export function maskGridSize(width: number, height: number): { cols: number; rows: number } {
  const long = Math.max(width, height);
  const cells = Math.min(FACE_MASK_GRID, long);
  const scale = cells / long;
  return {
    cols: Math.max(1, Math.min(width, Math.round(width * scale))),
    rows: Math.max(1, Math.min(height, Math.round(height * scale))),
  };
}

/** Pixelate a face crop (any format sharp decodes) and return JPEG bytes. */
export async function pixelateFaceCrop(input: Uint8Array): Promise<Buffer> {
  if (!input || input.byteLength === 0) throw new FaceMaskError("empty crop");
  try {
    // Decode once to raw RGB, applying EXIF orientation so the grid lines up
    // with what a browser would have shown.
    const { data, info } = await sharp(input, { limitInputPixels: MAX_INPUT_PIXELS, failOn: "error" })
      .rotate()
      .removeAlpha()
      .toColourspace("srgb")
      .raw()
      .toBuffer({ resolveWithObject: true });
    const { width, height, channels } = info;
    if (!width || !height) throw new FaceMaskError("crop has no pixels");

    const { cols, rows } = maskGridSize(width, height);
    const raw = { width, height, channels };

    // 1. Downscale: every output pixel is an average over its cell.
    const small = await sharp(data, { raw })
      .resize(cols, rows, { fit: "fill", kernel: "linear" })
      .raw()
      .toBuffer();

    // 2. Upscale with nearest-neighbour: one flat colour per cell.
    return await sharp(small, { raw: { width: cols, height: rows, channels } })
      .resize(width, height, { fit: "fill", kernel: "nearest" })
      .jpeg({ quality: 85, chromaSubsampling: "4:4:4" })
      .toBuffer();
  } catch (e) {
    if (e instanceof FaceMaskError) throw e;
    throw new FaceMaskError(e instanceof Error ? e.message : "mask failed");
  }
}
