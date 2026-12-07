"use server";

import { readRevealScope, REVEAL_REASON_MIN } from "@/lib/reveal-scope";

import { revalidatePath } from "next/cache";
import { headers } from "next/headers";
import { after } from "next/server";
import { z } from "zod";
import { requireAdmin } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { canReadRevealOutput, readRevealAuthority } from "@/lib/reveal-authority";
import { mlTriggerReveal, MLError } from "@/lib/ml-client";
import { ensureFreshReauth } from "@/lib/auth/step-up";
import { notifyRevealDecision } from "@/lib/notify";
import { auditRow, REVEAL_LEDGER_ACTIONS, revealLedgerDetail } from "@/lib/audit";
import { isDatabaseVerdict } from "@/lib/reveal-self-approval";

/**
 * 4-eyes reveal decisions. Both actions return a result object (never throw)
 * so the client form can show the reason inline, open the TOTP prompt on
 * REAUTH_REQUIRED, and disable the buttons while pending — a thrown server
 * action used to unmount the whole app shell into global-error.tsx.
 */
export type DecisionResult =
  | { ok: true }
  | {
      error: "REAUTH_REQUIRED" | "INVALID" | "NOT_FOUND" | "ALREADY_DECIDED" | "SELF" | "ML_FAILED" | "DB" | "AUDIT_UNAVAILABLE";
      detail?: string;
    };

const jobIdSchema = z.guid();
const reasonSchema = z.string().trim().min(3).max(500);

/**
 * Write one ledger row. Returns true only when the database confirmed it.
 * Callers that merely annotate ignore the answer; the approval ledger row is
 * load-bearing (claim_reveal_job requires it) and refuses on false.
 *
 * `jobId` becomes the row's subject_id (20261207120000). claim_reveal_job()
 * matches the REVEAL_APPROVE row by it; the follow-up rows of an approval
 * (*_ABORTED, REVEAL_APPROVE_DEFERRED) keep the same subject. REVEAL_REJECT
 * passes none: it is written after its state change, so while the web runs
 * ahead of the migration a subject would only cost the reject its audit row.
 */
async function audit(
  action: string,
  detail: string,
  userId: string,
  userEmail: string,
  jobId?: string,
): Promise<boolean> {
  const svc = createServiceClient();
  const h = await headers();
  const ip = h.get("x-forwarded-for")?.split(",")[0]?.trim() ?? null;
  try {
    const res = await svc
      .from("audit_log")
      .insert(auditRow({ action, detail, userId, userEmail, ip, subjectId: jobId }));
    if (res?.error) {
      console.error(`[reveal-approvals] audit insert ${action}:`, res.error.message);
      return false;
    }
    return true;
  } catch (e) {
    console.error(`[reveal-approvals] audit insert ${action}:`, e instanceof Error ? e.message : e);
    return false;
  }
}

export async function approveRevealAction(jobIdRaw: string): Promise<DecisionResult> {
  const ctx = await requireAdmin();
  // The approver is the party who actually triggers decryption — same
  // step-up as the requester needed to create the job.
  if (await ensureFreshReauth(ctx.user.id)) return { error: "REAUTH_REQUIRED" };
  const parsed = jobIdSchema.safeParse(jobIdRaw);
  if (!parsed.success) return { error: "INVALID" };
  const jobId = parsed.data;

  const svc = createServiceClient();
  const { data: job } = await svc
    .from("reveal_jobs")
    .select("id, status, requested_by, requested_email, recording_id, reveal_level, reason, request_scope")
    .eq("id", jobId)
    .maybeSingle();

  if (!job) return { error: "NOT_FOUND" };
  if (job.status !== "pending_approval") return { error: "ALREADY_DECIDED" };
  if (!job.reason || job.reason.trim().length < REVEAL_REASON_MIN || !readRevealScope(job.request_scope)) {
    return { error: "INVALID", detail: "Request reason or scope is missing; reject and resubmit." };
  }
  // Authority: approving is what actually triggers decryption, so the approver
  // must be allowed to see the output they are releasing. The page now reads
  // under RLS, but a hand-made request must not get past that.
  const authority = await readRevealAuthority(ctx.user.id);
  if ("error" in authority) return { error: "INVALID" };
  if (!canReadRevealOutput(authority.level, job.reveal_level)) return { error: "NOT_FOUND" };
  // 4-eyes: the approver MUST differ from the requester (also a DB CHECK).
  if (job.requested_by === ctx.user.id) return { error: "SELF" };

  // Ledger FIRST (migration 20261206120000). claim_reveal_job() runs a 4-eyes
  // job only while this approver's REVEAL_APPROVE row — subject_id = the job
  // (20261207120000) — exists, and the durable ML worker claims a queued row
  // within seconds without waiting for this action. So the row is committed
  // before the job can become queued, and an audit outage (or a web build
  // running ahead of that migration) refuses the approval.
  const approved = await audit(
    REVEAL_LEDGER_ACTIONS.APPROVE,
    revealLedgerDetail(job.id, `requested_by=${job.requested_email} → approved for durable processing`),
    ctx.user.id,
    ctx.user.email,
    job.id,
  );
  if (!approved) return { error: "AUDIT_UNAVAILABLE" };

  // Compare-and-set on status: two concurrent approvals (or approve+reject)
  // must not both pass — only the transition from pending_approval wins.
  const { data: transitioned, error } = await svc
    .from("reveal_jobs")
    .update({
      status: "queued",
      approved_by: ctx.user.id,
      approved_email: ctx.user.email,
      approved_at: new Date().toISOString(),
    })
    .eq("id", job.id)
    .eq("status", "pending_approval")
    .select("id");
  if (error) {
    console.error("[reveal-approvals] approve update:", error.message);
    // A SQLSTATE means the update rolled back: correct the ledger. Without one
    // the outcome is unknown — the row may be queued under this approval, and
    // the REVEAL_APPROVE row above is then exactly right — so it stands.
    if (isDatabaseVerdict(error)) {
      await audit(
        REVEAL_LEDGER_ACTIONS.APPROVE_ABORTED,
        revealLedgerDetail(job.id, `approval not applied (database refused: ${error.code}) · nothing queued`),
        ctx.user.id,
        ctx.user.email,
        job.id,
      );
    }
    return { error: "DB" };
  }
  if (!transitioned || transitioned.length === 0) {
    // Someone else decided first (approved or rejected): this approval did
    // not queue anything. The REVEAL_APPROVE row above stays (the ledger is
    // append-only); this row says it had no effect. It cannot authorise the
    // job either way: the claim pairs the row with reveal_jobs.approved_by.
    await audit(
      REVEAL_LEDGER_ACTIONS.APPROVE_ABORTED,
      revealLedgerDetail(job.id, "approval not applied — the request was already decided by someone else"),
      ctx.user.id,
      ctx.user.email,
      job.id,
    );
    return { error: "ALREADY_DECIDED" };
  }

  // Now that a second admin has approved, actually kick off the ML decrypt.
  // (start/route deliberately does NOT trigger — the 4-eyes gate lives here.)
  try {
    await mlTriggerReveal(job.id);
  } catch (e) {
    const msg = e instanceof MLError ? e.message : "ML service unreachable";
    await svc
      .from("reveal_jobs")
      .update({ error_message: `Awaiting worker: ${msg}` })
      .eq("id", job.id)
      .eq("status", "queued");
    await audit(
      "REVEAL_APPROVE_DEFERRED",
      `job ${job.id} approved but ML trigger failed: ${msg}`,
      ctx.user.id,
      ctx.user.email,
      job.id,
    );
    // The durable worker will discover the queued row. A late HTTP failure
    // must never overwrite processing/completed or undo a valid approval.
  }

  // Tell the requester after the action has returned; best-effort, never
  // affects the DecisionResult.
  after(() =>
    notifyRevealDecision({
      jobId: job.id,
      recordingId: job.recording_id,
      requesterId: job.requested_by,
      requesterEmail: job.requested_email,
      approved: true,
      deciderEmail: ctx.user.email,
    }),
  );
  revalidatePath("/reveal-approvals");
  return { ok: true };
}

export async function rejectRevealAction(jobIdRaw: string, reasonRaw: string): Promise<DecisionResult> {
  const ctx = await requireAdmin();
  if (await ensureFreshReauth(ctx.user.id)) return { error: "REAUTH_REQUIRED" };
  const parsedId = jobIdSchema.safeParse(jobIdRaw);
  const parsedReason = reasonSchema.safeParse(reasonRaw);
  if (!parsedId.success || !parsedReason.success) return { error: "INVALID" };

  const svc = createServiceClient();
  const { data: job } = await svc
    .from("reveal_jobs")
    .select("id, status, requested_by, requested_email, recording_id, reveal_level")
    .eq("id", parsedId.data)
    .maybeSingle();
  if (!job) return { error: "NOT_FOUND" };
  if (job.status !== "pending_approval") return { error: "ALREADY_DECIDED" };
  if (job.requested_by === ctx.user.id) return { error: "SELF" };
  // Rejecting decides an investigation, so it needs the same authority as
  // approving — otherwise a restricted admin can veto work they cannot see.
  const rejectAuthority = await readRevealAuthority(ctx.user.id);
  if ("error" in rejectAuthority) return { error: "INVALID" };
  if (!canReadRevealOutput(rejectAuthority.level, job.reveal_level)) return { error: "NOT_FOUND" };

  const { data: transitioned, error } = await svc
    .from("reveal_jobs")
    .update({
      status: "rejected",
      rejected_by: ctx.user.id,
      rejected_email: ctx.user.email,
      rejected_reason: parsedReason.data,
      rejected_at: new Date().toISOString(),
    })
    .eq("id", job.id)
    .eq("status", "pending_approval")
    .select("id");
  if (error) {
    console.error("[reveal-approvals] reject update:", error.message);
    return { error: "DB" };
  }
  if (!transitioned || transitioned.length === 0) return { error: "ALREADY_DECIDED" };

  await audit(
    "REVEAL_REJECT",
    `job ${job.id} reason=${parsedReason.data}`,
    ctx.user.id,
    ctx.user.email,
  );
  after(() =>
    notifyRevealDecision({
      jobId: job.id,
      recordingId: job.recording_id,
      requesterId: job.requested_by,
      requesterEmail: job.requested_email,
      approved: false,
      deciderEmail: ctx.user.email,
      reason: parsedReason.data,
    }),
  );
  revalidatePath("/reveal-approvals");
  return { ok: true };
}
