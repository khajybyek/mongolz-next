/**
 * lib/camera-visibility.ts — how pages tell a viewer that no camera has been
 * shared with them. Camera visibility is default-deny since migration
 * 20261207100000 (private.user_can_see_camera: admin, or a camera_permissions
 * row naming the caller), so such a viewer reads every camera list as empty;
 * the pages must say why instead of "no cameras" — and must not say it when
 * the read failed or the session lacks its second factor.
 */
import fs from "node:fs";
import path from "node:path";
import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "@/lib/database.generated";
import { t, type Lang } from "@/lib/i18n/translations";
import {
  NONE_SHARED_KEY,
  loadNoCameraShared,
  noCameraShared,
  visibleCameraCount,
} from "@/lib/camera-visibility";

const ROOT = path.resolve(__dirname, "..");
const read = (rel: string) => fs.readFileSync(path.join(ROOT, rel), "utf8");

describe("noCameraShared", () => {
  it("is true only for a non-admin whose camera read worked and found none", () => {
    expect(noCameraShared("viewer", 0)).toBe(true);
    expect(noCameraShared("viewer", 2)).toBe(false);
  });

  it("never tells an admin — admins see every camera", () => {
    for (const n of [0, 3, null]) expect(noCameraShared("admin", n)).toBe(false);
  });

  it("treats an unreadable or refused read as unknown, not as nothing shared", () => {
    expect(noCameraShared("viewer", null)).toBe(false);
    expect(noCameraShared("viewer", undefined)).toBe(false);
  });
});

describe("visibleCameraCount", () => {
  it("reads a head count, a row list, or nothing", () => {
    expect(visibleCameraCount({ count: 0, data: null, error: null })).toBe(0);
    expect(visibleCameraCount({ count: 4, data: null, error: null })).toBe(4);
    expect(visibleCameraCount({ data: [{ id: "a" }, { id: "b" }], error: null })).toBe(2);
    expect(visibleCameraCount({ data: [], error: null })).toBe(0);
    expect(visibleCameraCount({ data: null, error: null })).toBeNull();
    expect(visibleCameraCount({ count: Number.NaN, data: null, error: null })).toBeNull();
  });

  it("is null when the read failed, whatever else came back", () => {
    expect(visibleCameraCount({ count: 0, data: [], error: { message: "permission denied" } })).toBeNull();
  });
});

describe("loadNoCameraShared", () => {
  type Reply = { count: number | null; data: null; error: { message: string } | null };
  function fakeClient(opts: { reply?: Reply; mfaOk?: boolean; throws?: boolean }) {
    const from = jest.fn((table: string) => {
      expect(table).toBe("cameras");
      return {
        select: (_cols: string, o: { count: string; head: boolean }) => {
          expect(o).toEqual({ count: "exact", head: true });
          if (opts.throws) throw new Error("network");
          return Promise.resolve(opts.reply ?? { count: 0, data: null, error: null });
        },
      };
    });
    const rpc = jest.fn(async (fn: string) => {
      expect(fn).toBe("mfa_status");
      return { data: [{ mfa_ok: opts.mfaOk ?? true }], error: null };
    });
    return { client: { from, rpc } as unknown as SupabaseClient<Database>, from, rpc };
  }

  it("does not query for an admin", async () => {
    const f = fakeClient({});
    await expect(loadNoCameraShared(f.client, "admin")).resolves.toBe(false);
    expect(f.from).not.toHaveBeenCalled();
    expect(f.rpc).not.toHaveBeenCalled();
  });

  it("counts every visible camera, enabled or not, through the caller's RLS", async () => {
    await expect(loadNoCameraShared(fakeClient({}).client, "viewer")).resolves.toBe(true);
    await expect(
      loadNoCameraShared(fakeClient({ reply: { count: 1, data: null, error: null } }).client, "viewer"),
    ).resolves.toBe(false);
  });

  it("stays quiet when the session lacks its second factor — that also reads as empty", async () => {
    await expect(loadNoCameraShared(fakeClient({ mfaOk: false }).client, "viewer")).resolves.toBe(false);
  });

  it("stays quiet when the count fails or the client throws", async () => {
    await expect(
      loadNoCameraShared(fakeClient({ reply: { count: null, data: null, error: { message: "x" } } }).client, "viewer"),
    ).resolves.toBe(false);
    await expect(loadNoCameraShared(fakeClient({ throws: true }).client, "viewer")).resolves.toBe(false);
  });
});

describe("the message", () => {
  const LANGS: Lang[] = ["mn", "en", "kr"];

  it("exists in every language and sends the viewer to an administrator", () => {
    expect(NONE_SHARED_KEY).toBe("cam_none_shared");
    expect(t(NONE_SHARED_KEY, "en")).toMatch(/No camera has been shared with you/);
    expect(t(NONE_SHARED_KEY, "en")).toMatch(/administrator/);
    expect(t(NONE_SHARED_KEY, "mn")).toMatch(/админ/);
    expect(t(NONE_SHARED_KEY, "kr")).toMatch(/관리자/);
    for (const lang of LANGS) {
      expect(t("cam_none_shared_short", lang).length).toBeGreaterThan(0);
      expect(t("cam_none_shared_short", lang).length).toBeLessThan(t(NONE_SHARED_KEY, lang).length);
    }
  });

  it("no longer promises that lists and recordings stay available without live access", () => {
    for (const lang of LANGS) {
      expect(t("live_no_access_any", lang)).not.toMatch(/recordings|бичлэг|녹화/);
    }
  });
});

describe("pages that list cameras or recordings for a viewer use it", () => {
  it.each([
    ["app/(app)/playback/page.tsx", "noCameraShared("],
    ["app/(app)/grid/page.tsx", "loadNoCameraShared("],
    ["app/wall/page.tsx", "loadNoCameraShared("],
    ["app/(app)/live/page.tsx", "loadNoCameraShared("],
    ["app/(app)/dashboard/page.tsx", "noCameraShared("],
  ])("%s", (file, call) => {
    expect(read(file)).toContain(call);
  });

  it("the client views render the message when told to", () => {
    expect(read("app/wall/wall-view.tsx")).toContain('noneShared ? t("cam_none_shared")');
    expect(read("app/(app)/live/live-view.tsx")).toContain('noneShared ? t("cam_none_shared")');
  });

  it("/cameras stays admin-only, so it needs no viewer empty state", () => {
    expect(read("app/(app)/cameras/page.tsx")).toMatch(/await requireAdmin\(\)/);
  });
});
