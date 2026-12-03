"use server";

import { revalidatePath } from "next/cache";
import { z } from "zod";
import { createServiceClient } from "@/lib/supabase/server";
import { getT } from "@/lib/i18n/server";
import { scheduleSecurityEvent } from "@/lib/notify";
import { membershipExpiryFromDate } from "@/lib/privacy-levels";
import {
  privacyRpcError,
  requirePrivacyOfficerStepUp,
  type OfficerGateError,
} from "@/lib/privacy-officer";

/**
 * Privacy-officer actions on a case (incident): who is a member, until when,
 * and which attached faces are the designated person (tier 1) vs. involved
 * persons (tier 2). Each needs the officer flag; adding a member and setting
 * a tier also need a fresh TOTP step-up, removing a member (a narrowing
 * action) does not (lib/privacy-officer.ts). Each goes through a service-role RPC that re-checks
 * the officer flag with `p_actor` and writes incident_events + audit_log
 * itself. incident_members / incident_faces.tier are never written directly.
 */

type ActionResult = { error: string } | { ok: true };

const memberSchema = z.object({
  incident_id: z.guid(),
  user_id: z.guid(),
  // <input type="date"> — empty = no expiry.
  expires_on: z.string().max(10).optional(),
});

const removeSchema = z.object({
  incident_id: z.guid(),
  user_id: z.guid(),
});

const tierSchema = z.object({
  incident_id: z.guid(),
  face_id: z.guid(),
  tier: z.coerce.number().int().min(1).max(2),
});

function field(formData: FormData, name: string): string | undefined {
  const value = formData.get(name);
  return typeof value === "string" ? value : undefined;
}

async function message(code: OfficerGateError | "invalid" | "expired_date" | "self"): Promise<ActionResult> {
  if (code === "REAUTH_REQUIRED") return { error: "REAUTH_REQUIRED" };
  const { t } = await getT();
  if (code === "not_officer") return { error: t("cases_err_not_officer") };
  if (code === "invalid") return { error: t("cases_err_invalid") };
  if (code === "expired_date") return { error: t("cases_err_expiry_past") };
  if (code === "self") return { error: t("cases_err_member_self") };
  return { error: t("cases_err_unavailable") };
}

function refresh(incidentId: string) {
  revalidatePath("/cases");
  revalidatePath(`/cases/${incidentId}`);
}

/** Add a member, or change an existing member's expiry. */
export async function addCaseMemberAction(formData: FormData): Promise<ActionResult> {
  const parsed = memberSchema.safeParse({
    incident_id: field(formData, "incident_id"),
    user_id: field(formData, "user_id"),
    expires_on: field(formData, "expires_on") || undefined,
  });
  const target = parsed.success
    ? `add member incident=${parsed.data.incident_id} user=${parsed.data.user_id}`
    : "add member (invalid input)";
  const gate = await requirePrivacyOfficerStepUp(target);
  if (!gate.ok) return message(gate.error);
  if (!parsed.success) return message("invalid");

  const expiresAt = membershipExpiryFromDate(parsed.data.expires_on);
  if (expiresAt === undefined) return message("invalid");
  if (expiresAt !== null && Date.parse(expiresAt) <= Date.now()) return message("expired_date");

  const { incident_id, user_id } = parsed.data;
  // The officer grants, others view: an officer cannot add themselves (the
  // RPC refuses it too, with the same 42501 as "not an officer").
  if (user_id === gate.ctx.user.id) return message("self");
  try {
    const { error } = await createServiceClient().rpc("set_incident_member", {
      p_incident: incident_id,
      p_user: user_id,
      p_expires_at: expiresAt,
      p_actor: gate.ctx.user.id,
    });
    if (error) return message(privacyRpcError(error));
  } catch {
    return message("unavailable");
  }

  // Membership is what lets a member's privacy level restore faces in this
  // case's evidence — the other admins hear about it while it can be undone.
  scheduleSecurityEvent({
    action: "CASE_MEMBER_SET",
    actorId: gate.ctx.user.id,
    actorEmail: gate.ctx.user.email,
    detail: `incident=${incident_id} user=${user_id} expires=${expiresAt ?? "never"}`,
  });
  refresh(incident_id);
  return { ok: true };
}

export async function removeCaseMemberAction(formData: FormData): Promise<ActionResult> {
  const parsed = removeSchema.safeParse({
    incident_id: field(formData, "incident_id"),
    user_id: field(formData, "user_id"),
  });
  const target = parsed.success
    ? `remove member incident=${parsed.data.incident_id} user=${parsed.data.user_id}`
    : "remove member (invalid input)";
  // Removing access only narrows what anyone sees: one click, no step-up.
  const gate = await requirePrivacyOfficerStepUp(target, { stepUp: false });
  if (!gate.ok) return message(gate.error);
  if (!parsed.success) return message("invalid");

  try {
    // Returns false when the member was already gone — the outcome the
    // officer wanted either way.
    const { error } = await createServiceClient().rpc("remove_incident_member", {
      p_incident: parsed.data.incident_id,
      p_user: parsed.data.user_id,
      p_actor: gate.ctx.user.id,
    });
    if (error) return message(privacyRpcError(error));
  } catch {
    return message("unavailable");
  }
  refresh(parsed.data.incident_id);
  return { ok: true };
}

/** Tier 1 = the designated person of the case (P1+), tier 2 = involved (P2+). */
export async function setCaseFaceTierAction(formData: FormData): Promise<ActionResult> {
  const parsed = tierSchema.safeParse({
    incident_id: field(formData, "incident_id"),
    face_id: field(formData, "face_id"),
    tier: field(formData, "tier"),
  });
  const target = parsed.success
    ? `face tier incident=${parsed.data.incident_id} face=${parsed.data.face_id} tier=${parsed.data.tier}`
    : "face tier (invalid input)";
  const gate = await requirePrivacyOfficerStepUp(target);
  if (!gate.ok) return message(gate.error);
  if (!parsed.success) return message("invalid");

  const { incident_id, face_id, tier } = parsed.data;
  try {
    const { error } = await createServiceClient().rpc("set_incident_face_tier", {
      p_incident: incident_id,
      p_face: face_id,
      p_tier: tier,
      p_actor: gate.ctx.user.id,
    });
    if (error) return message(privacyRpcError(error));
  } catch {
    return message("unavailable");
  }
  if (tier === 1) {
    // Tier 1 widens disclosure: P1 members now see this face too.
    scheduleSecurityEvent({
      action: "CASE_FACE_TIER_SET",
      actorId: gate.ctx.user.id,
      actorEmail: gate.ctx.user.email,
      detail: `incident=${incident_id} face=${face_id} tier=1`,
    });
  }
  refresh(incident_id);
  return { ok: true };
}
