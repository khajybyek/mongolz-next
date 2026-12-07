/**
 * GET /api/audit/head — the public chain head used by the daily external
 * anchor. It must expose only id, row_hash and created_at, and fail closed.
 */
const state: { data: unknown; error: unknown; throws?: boolean } = { data: null, error: null };

jest.mock("@/lib/supabase/server", () => ({
  createServiceClient: () => ({
    rpc: async (name: string) => {
      if (state.throws) throw new Error("db offline");
      expect(name).toBe("audit_chain_head");
      return { data: state.data, error: state.error };
    },
  }),
}));

import { GET } from "@/app/api/audit/head/route";

beforeEach(() => {
  state.data = null;
  state.error = null;
  state.throws = false;
});

test("returns only id, row_hash and created_at", async () => {
  state.data = [{ id: 42, row_hash: "ab".repeat(32), created_at: "2026-12-05T00:00:00Z", action: "LOGIN" }];
  const res = await GET();
  expect(res.status).toBe(200);
  const body = await res.json();
  expect(Object.keys(body).sort()).toEqual(["created_at", "id", "row_hash", "served_at"]);
  expect(body.id).toBe(42);
  expect(res.headers.get("cache-control")).toContain("no-store");
});

test("rpc error → 503 without detail", async () => {
  state.error = { message: "permission denied for function audit_chain_head" };
  const res = await GET();
  expect(res.status).toBe(503);
  expect(await res.json()).toEqual({ error: "unavailable" });
});

test("exception → 503", async () => {
  state.throws = true;
  const res = await GET();
  expect(res.status).toBe(503);
});

test("empty chain → 404", async () => {
  state.data = [];
  expect((await GET()).status).toBe(404);
});
