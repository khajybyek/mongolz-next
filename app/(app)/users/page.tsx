import { PageHeader } from "@/components/ui/page-header";
import { Empty } from "@/components/ui/empty";
import { requireAdmin } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { formatDate } from "@/lib/utils";
import { isUserRole } from "@/lib/database.types";
import { getT } from "@/lib/i18n/server";
import { readPrivacyProfile } from "@/lib/case-access";
import { UsersTable } from "./users-table";
import { CreateUserForm } from "./create-user-form";

export const dynamic = "force-dynamic";

export default async function UsersPage() {
  const ctx = await requireAdmin();
  const { t } = await getT();
  const svc = createServiceClient();

  const [{ data: profiles }, privacyRows, caller] = await Promise.all([
    svc
      .from("profiles")
      .select("id, email, full_name, role, totp_enabled, is_super_admin, reveal_level, created_at, updated_at")
      .order("created_at", { ascending: false }),
    // Read apart from the main list: if the privacy columns are unreadable the
    // page still manages users, it just shows "—" and offers no level control.
    svc.from("profiles").select("id, privacy_level"),
    readPrivacyProfile(ctx.user.id),
  ]);
  const privacyLevels = new Map<string, number>(
    (privacyRows.error ? [] : (privacyRows.data ?? [])).map((row): [string, number] => [row.id, row.privacy_level]),
  );
  // Privacy officer (a designation, not the admin role) — only they may set
  // P0–P3. The action re-checks the flag and the RPC checks it a third time.
  const canSetPrivacyLevel = caller.ok && caller.isPrivacyOfficer && !privacyRows.error;

  return (
    <>
      <PageHeader
        title={t("users_title")}
        subtitle={`${profiles?.length ?? 0} ${t("users_subtitle")}`}
      />

      <CreateUserForm />

      {!profiles?.length ? (
        <Empty message={t("empty")} />
      ) : (
        <UsersTable
          users={profiles.flatMap((p) => {
            const role = p.role;
            if (!isUserRole(role)) return [];
            return [{
              id: p.id,
              email: p.email,
              full_name: p.full_name,
              role,
              totp_enabled: p.totp_enabled,
              is_super_admin: p.is_super_admin ?? false,
              reveal_level: (p as { reveal_level?: number }).reveal_level ?? 0,
              privacy_level: privacyLevels.get(p.id) ?? null,
              created_at: formatDate(p.created_at),
            }];
          })}
          currentUserId={ctx.user.id}
          canSetPrivacyLevel={canSetPrivacyLevel}
        />
      )}
    </>
  );
}
