/**
 * HTTP-level tests for /api/faces/[id]/secure-crop — the single endpoint every
 * gallery goes through (ADR 0009 / Tier 2). Auth, storage and the ML upstream
 * are mocked at the module boundary; the route code itself runs for real —
 * including the server-side pixelation (sharp is NOT mocked), so these tests
 * prove what bytes actually leave the server.
 */
import { NextRequest, NextResponse } from "next/server";
import sharp from "sharp";
import { FACE_MASK_GRID } from "@/lib/face-crop-mask";

type FaceRow = { image_path: string; crop_sealed: boolean } | null;

const state: {
  auth: "ok" | "unauthorized" | "forbidden";
  face: FaceRow;
  level: unknown;
  profileError?: boolean;
  profileThrows?: boolean;
  profileRole?: string;
  storageBytes: Uint8Array | null;
} = { auth: "ok", face: null, level: 0, storageBytes: null };

jest.mock("@/lib/supabase/auth", () => ({
  requireAdminApi: jest.fn(async () => {
    if (state.auth === "unauthorized") return { error: NextResponse.json({ error: "unauthorized" }, { status: 401 }) };
    if (state.auth === "forbidden") return { error: NextResponse.json({ error: "forbidden" }, { status: 403 }) };
    return { user: { id: "admin-1", email: "a@x" }, profile: { role: "admin" } };
  }),
  isAuthErr: (r: unknown) => typeof r === "object" && r !== null && "error" in r,
}));

jest.mock("@/lib/supabase/server", () => ({
  createServiceClient: () => ({
    from: (table: string) => ({
      select: () => ({
        eq: () => ({
          maybeSingle: async () => ({ data: table === "faces" ? state.face : null }),
          single: async () => {
            if (state.profileThrows) throw new Error("database offline");
            return {
              data: table === "profiles" ? { role: state.profileRole ?? "admin", reveal_level: state.level } : null,
              error: state.profileError ? { message: "database offline" } : null,
            };
          },
        }),
      }),
    }),
    storage: {
      from: () => ({
        download: async () =>
          state.storageBytes
            ? { data: new Blob([state.storageBytes as BlobPart]), error: null }
            : { data: null, error: { message: "not found" } },
      }),
    },
  }),
}));

const FACE = "11111111-2222-4333-8444-555555555555";

/**
 * A crop full of fine detail: deterministic pseudo-random noise, so the
 * standard deviation inside any small block is high (~70 grey levels).
 */
async function detailedJpeg(width: number, height: number): Promise<Uint8Array> {
  const px = Buffer.alloc(width * height * 3);
  let x = 12345;
  for (let i = 0; i < px.length; i++) {
    x = (x * 1103515245 + 12345) >>> 0;
    px[i] = x >>> 24;
  }
  return new Uint8Array(await sharp(px, { raw: { width, height, channels: 3 } }).jpeg({ quality: 95 }).toBuffer());
}

/**
 * Mean per-channel standard deviation inside `cell`×`cell` blocks (a 1 px
 * margin is skipped so JPEG ringing at block edges is not counted).
 */
async function blockDetail(bytes: Uint8Array, cell: number): Promise<{ width: number; height: number; meanStd: number }> {
  const { data, info } = await sharp(bytes).removeAlpha().raw().toBuffer({ resolveWithObject: true });
  const { width, height, channels } = info;
  const stds: number[] = [];
  for (let by = 0; by + cell <= height; by += cell) {
    for (let bx = 0; bx + cell <= width; bx += cell) {
      for (let c = 0; c < channels; c++) {
        const vals: number[] = [];
        for (let y = by + 1; y < by + cell - 1; y++) {
          for (let x = bx + 1; x < bx + cell - 1; x++) vals.push(data[(y * width + x) * channels + c]);
        }
        const mean = vals.reduce((a, b) => a + b, 0) / vals.length;
        stds.push(Math.sqrt(vals.reduce((a, b) => a + (b - mean) ** 2, 0) / vals.length));
      }
    }
  }
  return { width, height, meanStd: stds.reduce((a, b) => a + b, 0) / stds.length };
}

/** Assert `out` is the pixelated version of `src` (64×64 → 8 px cells). */
async function expectMasked(out: Uint8Array, src: Uint8Array) {
  expect(Buffer.from(out).equals(Buffer.from(src))).toBe(false);
  const cell = 64 / FACE_MASK_GRID;
  const before = await blockDetail(src, cell);
  const after = await blockDetail(out, cell);
  expect(after.width).toBe(64);
  expect(after.height).toBe(64);
  expect(before.meanStd).toBeGreaterThan(40); // the source really has detail
  expect(after.meanStd).toBeLessThan(3); // one flat colour per 8×8 cell
}

function call(id: string) {
  // Route modules read env at import time → set before requiring.
  process.env.NEXT_PUBLIC_ML_SERVICE_URL = "https://ml.test";
  process.env.ML_SERVICE_TOKEN = "tok";
  // eslint-disable-next-line @typescript-eslint/no-require-imports
  const { GET } = require("@/app/api/faces/[id]/secure-crop/route") as {
    GET: (req: NextRequest, ctx: { params: Promise<{ id: string }> }) => Promise<Response>;
  };
  return GET(new NextRequest(`http://localhost/api/faces/${id}/secure-crop`), { params: Promise.resolve({ id }) });
}

describe("GET /api/faces/[id]/secure-crop", () => {
  const realFetch = global.fetch;
  beforeEach(() => {
    state.auth = "ok";
    state.face = null;
    state.level = 0;
    state.profileError = false;
    state.profileThrows = false;
    state.profileRole = "admin";
    state.storageBytes = null;
    global.fetch = jest.fn() as unknown as typeof fetch;
  });
  afterAll(() => {
    global.fetch = realFetch;
  });

  it("rejects a non-UUID id before touching auth", async () => {
    const res = await call("../../etc/passwd");
    expect(res.status).toBe(400);
  });

  it("returns 401/403 from the auth helper untouched", async () => {
    state.auth = "unauthorized";
    expect((await call(FACE)).status).toBe(401);
    state.auth = "forbidden";
    expect((await call(FACE)).status).toBe(403);
  });

  it("404s an unknown face", async () => {
    expect((await call(FACE)).status).toBe(404);
  });

  it("serves a legacy plaintext crop from storage PIXELATED, without calling ML", async () => {
    const src = await detailedJpeg(64, 64);
    state.face = { image_path: "cam/legacy.jpg", crop_sealed: false };
    state.storageBytes = src;
    const res = await call(FACE);
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("image/jpeg");
    expect(res.headers.get("cache-control")).toContain("private");
    expect(res.headers.get("x-face-mask")).toBe(`pixelate-${FACE_MASK_GRID}`);
    await expectMasked(new Uint8Array(await res.arrayBuffer()), src);
    expect(global.fetch).not.toHaveBeenCalled();
  });

  it("proxies a sealed crop through ML with the caller's reveal_level and pixelates the decrypt", async () => {
    const src = await detailedJpeg(64, 64);
    state.face = { image_path: "cam/sealed.jpg", crop_sealed: true };
    state.level = 2;
    (global.fetch as jest.Mock).mockResolvedValue(
      new Response(src as BlobPart, { status: 200, headers: { "content-type": "image/jpeg" } }),
    );
    const res = await call(FACE);
    expect(res.status).toBe(200);
    const [url, init] = (global.fetch as jest.Mock).mock.calls[0] as [string, RequestInit];
    expect(url).toBe(`https://ml.test/face/${FACE}/secure-crop?level=2`);
    expect((init.headers as Record<string, string>).Authorization).toBe("Bearer tok");
    expect(res.headers.get("x-face-mask")).toBe(`pixelate-${FACE_MASK_GRID}`);
    await expectMasked(new Uint8Array(await res.arrayBuffer()), src);
  });

  it("never returns the source when it cannot be masked (fail closed)", async () => {
    state.face = { image_path: "cam/sealed.jpg", crop_sealed: true };
    const garbage = new Uint8Array([0xff, 0xd8, 0xff, 0xd9, 1, 2, 3]);
    (global.fetch as jest.Mock).mockResolvedValue(new Response(garbage as BlobPart, { status: 200 }));
    const res = await call(FACE);
    expect(res.status).toBe(503);
    expect(res.headers.get("content-type")).toContain("application/json");
    expect(await res.json()).toMatchObject({ code: "CROP_MASK_FAILED" });

    state.face = { image_path: "cam/legacy.jpg", crop_sealed: false };
    state.storageBytes = garbage;
    expect((await call(FACE)).status).toBe(503);
  });

  it("refuses an oversized upstream crop instead of buffering it", async () => {
    state.face = { image_path: "cam/sealed.jpg", crop_sealed: true };
    (global.fetch as jest.Mock).mockResolvedValue(
      new Response(new Uint8Array(6 * 1024 * 1024) as BlobPart, { status: 200 }),
    );
    expect((await call(FACE)).status).toBe(502);
  });

  it.each([undefined, null, "0", -1, 100, 0.5, NaN])("denies malformed authority %p without decrypting", async (level) => {
    state.face = { image_path: "cam/sealed.jpg", crop_sealed: true };
    state.level = level;
    expect((await call(FACE)).status).toBe(403);
    expect(global.fetch).not.toHaveBeenCalled();
  });

  it("fails closed on returned and thrown profile lookup errors", async () => {
    state.face = { image_path: "cam/sealed.jpg", crop_sealed: true };
    state.profileError = true;
    expect((await call(FACE)).status).toBe(503);
    state.profileError = false;
    state.profileThrows = true;
    expect((await call(FACE)).status).toBe(503);
    expect(global.fetch).not.toHaveBeenCalled();
  });

  it("denies a role revoked since session lookup", async () => {
    state.profileRole = "viewer";
    expect((await call(FACE)).status).toBe(403);
    expect(global.fetch).not.toHaveBeenCalled();
  });

  it("denies legacy plaintext without proof of a restricted caller's scope", async () => {
    state.level = 3;
    state.face = { image_path: "cam/legacy.jpg", crop_sealed: false };
    state.storageBytes = new Uint8Array([1, 2]);
    expect((await call(FACE)).status).toBe(403);
  });

  it("maps an ML 403 (below authority) to 403 and other failures to 502", async () => {
    state.face = { image_path: "cam/sealed.jpg", crop_sealed: true };
    (global.fetch as jest.Mock).mockResolvedValueOnce(new Response("no", { status: 403 }));
    expect((await call(FACE)).status).toBe(403);
    (global.fetch as jest.Mock).mockResolvedValueOnce(new Response("boom", { status: 500 }));
    expect((await call(FACE)).status).toBe(502);
    (global.fetch as jest.Mock).mockRejectedValueOnce(new Error("ECONNREFUSED"));
    expect((await call(FACE)).status).toBe(502);
  });
});
