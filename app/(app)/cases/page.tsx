import Link from "next/link";
import { BriefcaseBusiness, CalendarClock, Clock, Eye } from "lucide-react";
import { PageHeader } from "@/components/ui/page-header";
import { Badge } from "@/components/ui/badge";
import { Empty } from "@/components/ui/empty";
import { requireOperator } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { readPrivacyProfile } from "@/lib/case-access";
import { getT } from "@/lib/i18n/server";
import { formatDate } from "@/lib/utils";
import { incidentPriorityLabel, incidentStatusLabel } from "@/lib/incident-copy";
import {
  incidentPriorityVariant,
  incidentStatusVariant,
  isIncidentPriority,
  isIncidentStatus,
} from "@/lib/incidents";
import {
  effectiveCaseLevel,
  formatPrivacyLevel,
  isMembershipActive,
  privacyLevelLabelKey,
  type CaseMembership,
} from "@/lib/privacy-levels";

export const dynamic = "force-dynamic";

/**
 * "My cases": the incidents whose evidence the caller may open at their
 * privacy level. A viewer sees the cases they are an active member of;
 * admins (who view non-member cases at P0) and privacy officers (who manage
 * members) see every case.
 */
export default async function CasesPage() {
  const ctx = await requireOperator();
  const { t, lang } = await getT();
  const svc = createServiceClient();

  const [privacy, memberRes] = await Promise.all([
    readPrivacyProfile(ctx.user.id),
    svc.from("incident_members").select("incident_id, expires_at").eq("user_id", ctx.user.id),
  ]);

  const header = (
    <PageHeader
      title={t("cases_title")}
      subtitle={t("cases_subtitle")}
      icon={<BriefcaseBusiness className="h-5 w-5" />}
    />
  );

  if (!privacy.ok || memberRes.error) {
    return (
      <>
        {header}
        <Empty icon={BriefcaseBusiness} message={t("cases_unavailable")} />
      </>
    );
  }

  const now = new Date();
  const memberships = new Map<string, CaseMembership>(
    (memberRes.data ?? []).map((row): [string, CaseMembership] => [row.incident_id, { expiresAt: row.expires_at }]),
  );
  const activeIds = [...memberships]
    .filter(([, membership]) => isMembershipActive(membership, now))
    .map(([incidentId]) => incidentId);
  const seesAll = ctx.profile.role === "admin" || privacy.isPrivacyOfficer;

  let rows: Array<{ id: string; title: string; status: string; priority: string; updated_at: string }> = [];
  let failed = false;
  if (seesAll || activeIds.length > 0) {
    let query = svc
      .from("incidents")
      .select("id, title, status, priority, updated_at")
      .order("updated_at", { ascending: false })
      .limit(200);
    if (!seesAll) query = query.in("id", activeIds);
    const { data, error } = await query;
    failed = Boolean(error);
    rows = data ?? [];
  }

  const cases = rows.flatMap((row) => {
    if (!isIncidentStatus(row.status) || !isIncidentPriority(row.priority)) return [];
    const membership = memberships.get(row.id) ?? null;
    const active = isMembershipActive(membership, now);
    const level = effectiveCaseLevel({
      role: ctx.profile.role,
      privacyLevel: privacy.privacyLevel,
      membership,
      now,
    });
    return [{ ...row, status: row.status, priority: row.priority, level, active, membership }];
  });

  return (
    <>
      {header}
      {failed ? (
        <Empty icon={BriefcaseBusiness} message={t("cases_unavailable")} />
      ) : cases.length === 0 ? (
        <Empty icon={BriefcaseBusiness} message={t("cases_empty")} description={t("cases_empty_desc")} />
      ) : (
        <div className="grid grid-cols-1 gap-3 xl:grid-cols-2">
          {cases.map((item) => (
            <Link
              key={item.id}
              href={`/cases/${item.id}` as never}
              className="card group p-4 transition-colors hover:border-accent/40"
            >
              <div className="flex items-start justify-between gap-3">
                <h2 className="min-w-0 truncate font-semibold text-text transition-colors group-hover:text-accent">
                  {item.title}
                </h2>
                <div className="flex shrink-0 flex-wrap justify-end gap-1.5">
                  <Badge variant={incidentPriorityVariant(item.priority)}>{incidentPriorityLabel(item.priority, lang)}</Badge>
                  <Badge variant={incidentStatusVariant(item.status)} dot>{incidentStatusLabel(item.status, lang)}</Badge>
                </div>
              </div>
              <div className="mt-4 flex flex-wrap items-center gap-x-4 gap-y-2 text-xs text-text-soft">
                <span className="inline-flex items-center gap-1.5">
                  <Eye className="h-3.5 w-3.5" />
                  {item.level === null ? (
                    t("cases_level_none")
                  ) : (
                    <>
                      {t("cases_your_level")}: <strong className="font-semibold text-text">{formatPrivacyLevel(item.level)}</strong>
                      <span className="text-text-muted">· {t(privacyLevelLabelKey(item.level))}</span>
                    </>
                  )}
                </span>
                {item.active ? (
                  item.membership?.expiresAt ? (
                    <span className="inline-flex items-center gap-1.5">
                      <CalendarClock className="h-3.5 w-3.5" />
                      {t("cases_member_until")} {formatDate(item.membership.expiresAt)}
                    </span>
                  ) : (
                    <Badge variant="info">{t("cases_member")}</Badge>
                  )
                ) : item.membership ? (
                  <Badge variant="muted">{t("cases_member_expired")}</Badge>
                ) : null}
                <span className="ml-auto inline-flex items-center gap-1.5">
                  <Clock className="h-3.5 w-3.5" />
                  {formatDate(item.updated_at)}
                </span>
              </div>
            </Link>
          ))}
        </div>
      )}
    </>
  );
}
