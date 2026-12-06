/**
 * Public head of the audit hash chain, for external anchoring.
 *
 * Returns only the newest audit_log row's id, row_hash and created_at — no
 * action, user, e-mail, IP or detail. A daily GitHub Actions job
 * (.github/workflows/audit-anchor.yml) records this value outside the
 * database with an RFC 3161 timestamp, so a database administrator who
 * rewrites history and recomputes the chain no longer matches the anchor.
 */
import { NextResponse } from "next/server";
import { createServiceClient } from "@/lib/supabase/server";

export const dynamic = "force-dynamic";

type Head = { id: number; row_hash: string | null; created_at: string };

export async function GET() {
  try {
    const svc = createServiceClient();
    const { data, error } = await svc.rpc("audit_chain_head");
    if (error) {
      return NextResponse.json({ error: "unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
    }
    const row = (Array.isArray(data) ? data[0] : data) as Head | undefined;
    if (!row || typeof row.id !== "number" || !row.row_hash) {
      return NextResponse.json({ error: "empty" }, { status: 404, headers: { "Cache-Control": "no-store" } });
    }
    return NextResponse.json(
      { id: row.id, row_hash: row.row_hash, created_at: row.created_at, served_at: new Date().toISOString() },
      { headers: { "Cache-Control": "no-store, max-age=0" } },
    );
  } catch {
    return NextResponse.json({ error: "unavailable" }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
}
