import { notFound } from "next/navigation";
import { BriefcaseBusiness, CalendarClock, Eye, Film, ScanFace, Trash2, UserPlus, Users } from "lucide-react";
import { PageHeader } from "@/components/ui/page-header";
import { Badge } from "@/components/ui/badge";
import { Empty } from "@/components/ui/empty";
import { FaceThumb } from "@/components/face-thumb";
import { StepUpForm } from "@/components/step-up-form";
import { requireOperator } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { resolveCaseAccess } from "@/lib/case-access";
import { getT } from "@/lib/i18n/server";
import { cn, formatDate } from "@/lib/utils";
import { incidentPriorityLabel, incidentStatusLabel } from "@/lib/incident-copy";
import {
  incidentPriorityVariant,
  incidentStatusVariant,
  isIncidentPriority,
  isIncidentStatus,
} from "@/lib/incidents";
import {
  FACE_TIERS,
  FACE_TIER_LABEL_KEYS,
  PRIVACY_LEVELS,
  formatPrivacyLevel,
  isFaceTier,
  isMembershipActive,
  privacyLevelDescKey,
  privacyLevelLabelKey,
} from "@/lib/privacy-levels";
import { UUID_RE } from "@/lib/workflow-query";
import { addCaseMemberAction, removeCaseMemberAction, setCaseFaceTierAction } from "../actions";

export const dynamic = "force-dynamic";

type EvidenceRow = {
  id: string;
  recording_id: string | null;
  recording_filename: string;
  camera_name: string | null;
  recording_started_at: string;
  clip_start_sec: number;
  clip_end_sec: number;
  note: string | null;
};

type CaseFace = {
  face_id: string;
  tier: number;
  face: { id: string; filename: string; crop_sealed: boolean; detected_at: string } | null;
};

/**
 * One case at the caller's privacy level: the evidence clips render through
 * /api/cases/[id]/evidence/[evidenceId]/view, which recomputes the level on
 * the server for every request. Privacy officers also get the Members and
 * Faces panels; nobody else sees who else is on the case.
 */
export default async function CaseDetailPage({ params }: { params: Promise<{ id: string }> }) {
  const ctx = await requireOperator();
  const { id } = await params;
  if (!UUID_RE.test(id)) notFound();
  const { t, lang } = await getT();

  const access = await resolveCaseAccess(id, { id: ctx.user.id, role: ctx.profile.role });
  if (!access.ok) {
    return (
      <>
        <PageHeader title={t("cases_title")} icon={<BriefcaseBusiness className="h-5 w-5" />} />
        <Empty icon={BriefcaseBusiness} message={t("cases_unavailable")} />
      </>
    );
  }
  const officer = access.isPrivacyOfficer;
  // Not a member, not an admin, not an officer: the case does not exist as
  // far as this caller is concerned.
  if (access.level === null && !officer) notFound();

  const svc = createServiceClient();
  const [incidentRes, evidenceRes] = await Promise.all([
    svc.from("incidents").select("id, title, description, status, priority").eq("id", id).maybeSingle(),
    svc
      .from("incident_recordings")
      .select("id, recording_id, recording_filename, camera_name, recording_started_at, clip_start_sec, clip_end_sec, note")
      .eq("incident_id", id)
      .order("added_at", { ascending: false }),
  ]);
  const incident = incidentRes.data;
  if (!incident || !isIncidentStatus(incident.status) || !isIncidentPriority(incident.priority)) notFound();
  const evidence = (evidenceRes.data ?? []) as EvidenceRow[];

  // Officer-only reads. Everyone else never loads the member list or the
  // face tiers of the case.
  let members: Array<{ user_id: string; expires_at: string | null; added_at: string }> = [];
  let faces: CaseFace[] = [];
  let people: Array<{ id: string; email: string; full_name: string | null; role: string }> = [];
  let officerReadFailed = false;
  if (officer) {
    const [memberRes, faceRes, peopleRes] = await Promise.all([
      svc.from("incident_members").select("user_id, expires_at, added_at").eq("incident_id", id).order("added_at"),
      svc
        .from("incident_faces")
        .select("face_id, tier, face:faces(id, filename, crop_sealed, detected_at)")
        .eq("incident_id", id)
        .order("added_at"),
      svc.from("profiles").select("id, email, full_name, role").order("email"),
    ]);
    officerReadFailed = Boolean(memberRes.error || faceRes.error || peopleRes.error);
    members = memberRes.data ?? [];
    faces = (faceRes.data ?? []) as unknown as CaseFace[];
    people = peopleRes.data ?? [];
  }
  const personLabel = (userId: string) => {
    const person = people.find((p) => p.id === userId);
    if (!person) return `${userId.slice(0, 8)}…`;
    return person.full_name ? `${person.full_name} · ${person.email}` : person.email;
  };
  // Auditors never view footage, so membership would grant them nothing; the
  // officer cannot add themselves (set_incident_member refuses it).
  const candidates = people.filter(
    (p) => (p.role === "admin" || p.role === "viewer") && p.id !== ctx.user.id,
  );
  const now = new Date();
  const level = access.level;

  return (
    <>
      <PageHeader
        title={incident.title}
        subtitle={incident.description ?? t("cases_subtitle")}
        icon={<BriefcaseBusiness className="h-5 w-5" />}
        breadcrumbs={[{ label: t("nav_cases"), href: "/cases" }, { label: incident.title }]}
        actions={
          <>
            <Badge variant={incidentPriorityVariant(incident.priority)}>{incidentPriorityLabel(incident.priority, lang)}</Badge>
            <Badge variant={incidentStatusVariant(incident.status)} dot>{incidentStatusLabel(incident.status, lang)}</Badge>
          </>
        }
      />

      <div className="grid grid-cols-1 gap-5 xl:grid-cols-[minmax(0,1.55fr)_minmax(20rem,0.8fr)]">
        <div className="space-y-5">
          <section className="card space-y-3" aria-labelledby="case-level-title">
            <h2 id="case-level-title" className="section-title flex items-center gap-2">
              <Eye className="h-4 w-4 text-accent" />
              {level === null ? t("cases_level_none") : `${t("cases_your_level")}: ${formatPrivacyLevel(level)} · ${t(privacyLevelLabelKey(level))}`}
            </h2>
            <p className="text-sm text-text-soft">
              {level === null ? t("cases_level_none_desc") : t(privacyLevelDescKey(level))}
            </p>
            {access.membership && (
              <p className="flex items-center gap-1.5 text-xs text-text-muted">
                <CalendarClock className="h-3.5 w-3.5" />
                {isMembershipActive(access.membership, now)
                  ? access.membership.expiresAt
                    ? `${t("cases_member_until")} ${formatDate(access.membership.expiresAt)}`
                    : t("cases_member")
                  : t("cases_member_expired")}
              </p>
            )}
            <ul className="grid grid-cols-1 gap-2 border-t border-border pt-3 sm:grid-cols-2" aria-label={t("cases_level_legend")}>
              {PRIVACY_LEVELS.map((p) => (
                <li
                  key={p}
                  className={cn(
                    "rounded-lg border px-3 py-2 text-xs",
                    p === level ? "border-accent/50 bg-accent/5" : "border-border",
                  )}
                >
                  <span className="font-semibold text-text">{formatPrivacyLevel(p)} · {t(privacyLevelLabelKey(p))}</span>
                  <span className="mt-0.5 block text-text-muted">{t(privacyLevelDescKey(p))}</span>
                </li>
              ))}
            </ul>
          </section>

          <section className="card space-y-4">
            <h2 className="section-title flex items-center gap-2">
              <Film className="h-4 w-4 text-info" />
              {t("cases_evidence")} <Badge>{evidence.length}</Badge>
            </h2>
            {evidenceRes.error ? (
              <p role="alert" className="text-sm text-danger">{t("cases_unavailable")}</p>
            ) : evidence.length === 0 ? (
              <Empty size="compact" icon={Film} message={t("cases_no_evidence")} />
            ) : (
              <div className="grid grid-cols-1 gap-3 lg:grid-cols-2">
                {evidence.map((item) => (
                  <article key={item.id} className="rounded-xl border border-border p-3">
                    <p className="truncate text-sm font-medium text-text">{item.recording_filename}</p>
                    <p className="mt-1 text-xs text-text-muted">
                      {item.camera_name ?? "—"} · {formatDate(item.recording_started_at)} ·{" "}
                      {Number(item.clip_start_sec).toFixed(1)}s – {Number(item.clip_end_sec).toFixed(1)}s
                    </p>
                    {item.note && (
                      <p className="mt-2 whitespace-pre-wrap break-words text-xs leading-relaxed text-text-muted">{item.note}</p>
                    )}
                    <div className="mt-3">
                      {level === null ? (
                        <p className="text-xs text-text-muted">{t("cases_level_none_desc")}</p>
                      ) : !item.recording_id ? (
                        <p className="text-xs text-text-muted">{t("cases_source_gone")}</p>
                      ) : (
                        // preload="none": each clip is rendered by the ML service
                        // on demand — only start a render when someone presses play.
                        <video
                          controls
                          playsInline
                          preload="none"
                          controlsList="nodownload"
                          className="aspect-video w-full rounded-lg bg-black"
                          src={`/api/cases/${id}/evidence/${item.id}/view`}
                          aria-label={`${item.recording_filename} — ${formatPrivacyLevel(level)}`}
                        />
                      )}
                    </div>
                  </article>
                ))}
              </div>
            )}
          </section>
        </div>

        {officer && (
          <aside className="space-y-5">
            {officerReadFailed && (
              <p role="alert" className="text-sm text-danger">{t("cases_unavailable")}</p>
            )}

            <section className="card space-y-4">
              <h2 className="section-title flex items-center gap-2">
                <Users className="h-4 w-4 text-accent" />
                {t("cases_members")} <Badge>{members.length}</Badge>
              </h2>
              {members.length === 0 ? (
                <Empty size="compact" icon={Users} message={t("cases_no_members")} />
              ) : (
                <ul className="divide-y divide-border rounded-xl border border-border">
                  {members.map((m) => {
                    const active = isMembershipActive({ expiresAt: m.expires_at }, now);
                    return (
                      <li key={m.user_id} className="flex items-center justify-between gap-3 p-3">
                        <div className="min-w-0 text-xs">
                          <p className="truncate font-medium text-text">{personLabel(m.user_id)}</p>
                          <p className="mt-0.5 text-text-muted">
                            {!active
                              ? t("cases_member_expired")
                              : m.expires_at
                                ? `${t("cases_member_until")} ${formatDate(m.expires_at)}`
                                : t("cases_no_expiry")}
                          </p>
                        </div>
                        <StepUpForm action={removeCaseMemberAction} stepUpDescription={t("cases_step_up_desc")}>
                          <input type="hidden" name="incident_id" value={id} />
                          <input type="hidden" name="user_id" value={m.user_id} />
                          <button
                            type="submit"
                            className="btn-icon hover:bg-danger-soft hover:text-danger"
                            title={t("cases_remove_member")}
                            aria-label={`${t("cases_remove_member")} — ${personLabel(m.user_id)}`}
                          >
                            <Trash2 className="h-3.5 w-3.5" />
                          </button>
                        </StepUpForm>
                      </li>
                    );
                  })}
                </ul>
              )}

              <StepUpForm
                action={addCaseMemberAction}
                className="space-y-3 border-t border-border pt-4"
                stepUpDescription={t("cases_step_up_desc")}
                resetOnSuccess
              >
                <h3 className="flex items-center gap-1.5 text-sm font-semibold">
                  <UserPlus className="h-4 w-4" />
                  {t("cases_add_member")}
                </h3>
                <input type="hidden" name="incident_id" value={id} />
                <select name="user_id" required aria-label={t("cases_pick_user")} className="select text-sm">
                  <option value="">{t("cases_pick_user")}</option>
                  {candidates.map((p) => (
                    <option key={p.id} value={p.id}>
                      {p.full_name ? `${p.full_name} · ${p.email}` : p.email}
                    </option>
                  ))}
                </select>
                <label className="block">
                  <span className="label">{t("cases_expires_on")}</span>
                  <input type="date" name="expires_on" className="input text-sm" aria-describedby="case-expiry-hint" />
                </label>
                <p id="case-expiry-hint" className="helper mt-0">{t("cases_expires_hint")}</p>
                <button type="submit" className="btn-primary w-full text-sm">{t("cases_add_member")}</button>
              </StepUpForm>
            </section>

            <section className="card space-y-4">
              <h2 className="section-title flex items-center gap-2">
                <ScanFace className="h-4 w-4 text-accent" />
                {t("cases_faces")} <Badge>{faces.length}</Badge>
              </h2>
              <p className="helper mt-0">{t("cases_faces_hint")}</p>
              {faces.length === 0 ? (
                <Empty size="compact" icon={ScanFace} message={t("cases_no_faces")} />
              ) : (
                <ul className="space-y-3">
                  {faces.map((row) => (
                    <li key={row.face_id} className="flex items-center gap-3 rounded-xl border border-border p-3">
                      <FaceThumb
                        faceId={row.face_id}
                        alt={row.face?.filename}
                        sealed={row.face?.crop_sealed}
                        className="h-16 w-16 shrink-0 rounded-lg"
                      />
                      <div className="min-w-0 flex-1 space-y-2 text-xs">
                        <p className="truncate text-text-muted">{row.face ? formatDate(row.face.detected_at) : "—"}</p>
                        <StepUpForm
                          action={setCaseFaceTierAction}
                          className="flex items-center gap-2"
                          stepUpDescription={t("cases_step_up_desc")}
                          revertUnsaved
                        >
                          <input type="hidden" name="incident_id" value={id} />
                          <input type="hidden" name="face_id" value={row.face_id} />
                          <select
                            name="tier"
                            defaultValue={isFaceTier(row.tier) ? row.tier : 2}
                            aria-label={t("cases_face_tier")}
                            className="select min-w-0 flex-1 text-xs"
                          >
                            {FACE_TIERS.map((tier) => (
                              <option key={tier} value={tier}>{t(FACE_TIER_LABEL_KEYS[tier])}</option>
                            ))}
                          </select>
                          <button type="submit" className="btn-secondary btn-sm">{t("save_btn")}</button>
                        </StepUpForm>
                      </div>
                    </li>
                  ))}
                </ul>
              )}
            </section>
          </aside>
        )}
      </div>
    </>
  );
}
