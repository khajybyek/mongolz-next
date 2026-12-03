# 0014 — Case-scoped privacy levels (P0–P3) for evidence playback

* **Status:** Accepted · implemented on `feature/privacy-levels` (not deployed)
* **Date:** 2026-12-03
* **Relates to:** [0003](0003-four-eyes-reveal-approval.md) (reveal jobs stay
  as they are), [0005](0005-supabase-rls-as-authorization.md) (member read
  policies), [0009](0009-hierarchical-per-face-keys.md) (per-face keys, not
  used here), [0010](0010-on-demand-blurred-view.md) (encrypted original +
  render at view time), [0011](0011-mfa-at-the-data-tier.md) (`mfa_ok()` on
  every new policy), [0012](0012-privacy-schedules-tightening-only.md)
  (private spans still mask)

## Context

Every viewer sees the same masked video. The only way to see a face is a
reveal job (ADR 0003): an admin requests it, a second admin approves it, and
the job un-masks the faces that match chosen targets. That ties face access
to the **system role**. Whoever administers the system is also the person who
can see faces.

The advisor's review of the thesis (2026-12-03) asked for the opposite model,
using a parking-lot collision as the example:

* A guard or the first police officer at the scene needs to confirm that two
  cars collided. They do not need any face.
* The investigator needs the driver's face.
* If someone was injured, the prosecutor needs every person involved in the
  accident.
* A court can order the whole clip, including bystanders.

Each authority sees exactly its scope; the rest stays masked. The system
admin is not one of these authorities. Logging in at a level is the
authorisation, so there is no approval step at viewing time.

ADR 0010 already keeps the encrypted original and renders the masked view
on request. The reveal job already keeps chosen faces visible by embedding
match. The incident workspace already groups alerts, faces and evidence clips
into a case. What is missing is a level per account, membership per case,
and a tier per face.

## Decision

**1. A privacy level separate from the role.** `profiles.privacy_level` is
0–3 and defaults to 0. Admins and the super admin start at P0 like everyone
else. Auditor accounts cannot hold a level above 0.

| Level | Example authority | Faces restored in the case's clips |
|---|---|---|
| P0 | guard, operator, admin, first police officer | none |
| P1 | investigator | tier 1 (designated person, e.g. driver) |
| P2 | prosecutor | tier 1 and tier 2 (everyone involved) |
| P3 | court | every face in the clip, bystanders included |

**2. The level applies only inside a case.** `incident_members(incident_id,
user_id, expires_at)` lists who may open a case. A level outside a case
restores nothing. A membership can expire. Admins who are not members still
open the case, at P0.

**3. A tier per attached face.** `incident_faces.tier` is 1 (designated) or
2 (involved, the default for an attachment). Faces that are not attached are
bystanders (tier 3). A member sees a face unmasked when
`tier ≤ privacy_level`, the no-read-up rule of Bell–LaPadula.

**4. A privacy officer, not the admin, grants all three.**
`profiles.is_privacy_officer` marks the CPO. Only a CPO can change levels,
membership and tiers, through four service-role RPCs that re-check the acting
officer (`set_privacy_level`, `set_incident_member`, `remove_incident_member`,
`set_incident_face_tier`). A CPO cannot change their own level or add
themselves to a case. The operator appoints a CPO with SQL. A trigger audits
every change of `privacy_level` and `is_privacy_officer`, whichever path made
it.

Granting needs a fresh TOTP step-up (ADR 0006): adding a member, setting a
tier, changing a level. Removing a member narrows access and is one click.
The step-up and TOTP setup are admin-only today, so in practice the CPO is an
admin account that also carries the flag. The role alone grants nothing: an
admin without the flag is refused and stays at P0.

**5. The renderer decides from the server-side level.** The web route
computes the caller's level from their own profile and membership (never from
the request) and asks the ML service for the clip at that level:

* P0 renders the masked evidence clip, as `/evidence-clip` does today.
* P1 and P2 fetch `incident_scope_faces(incident, level)`, the embeddings of
  attached faces with `tier ≤ level`. The reveal job's selective masker keeps
  faces matching one of them (cosine ≥ 0.45) and masks every other face.
* P3 keeps every detected face visible.

Privacy zones and private-mode spans (ADR 0012) still mask at every level.
Every frame carries the viewer and the time as a watermark. Each view writes
an audit row.

**6. Reads are scoped in the database too.** New permissive policies let an
active member read the case, its evidence clips and only the `incident_faces`
rows their level restores. Every policy also requires `mfa_ok()`. Users can
read their own membership. Admins and CPOs can read all memberships.

## Alternatives considered

* **Approval chains per level** (viewer asks operator, operator asks admin).
  The advisor rejected this. Escalating through people who do not hold the
  authority adds nothing. The grant is made once, by the CPO, and is audited.
* **Level per case instead of per account.** That is more flexible, but it
  lets the CPO hand out P3 case by case. A judge is P3 in every case they are
  a member of. Membership already limits the scope.
* **Reuse `reveal_level` (ADR 0009).** That column orders the faces of one
  recording by detection order (`chain_index`). It is not a case, and it does
  not say who the person is. Keeping the two separate avoids changing reveal
  behaviour.
* **Tier keys instead of a render boundary.** The thesis draft derives
  `K_P2 = SHA256(K_P3)` and `K_P1 = SHA256(K_P2)` from the ADR 0009 chain, so
  a higher level can derive a lower key and not the reverse. This change does
  **not** implement that. The ML service holds the master key and decides at
  render time. Per-tier keys would need a crop or segment encrypted per tier
  at capture time, before any case exists. That is left as future work.

## Consequences

* **Nobody approves a viewing.** A CPO who grants P3 to the wrong account
  exposes every face in that case. The mitigations are the audit rows, the
  security-event notification to the other admins, expiry on membership, and
  the rule that a CPO cannot grant themselves.
* **Restoration depends on detection and matching.** A face the detector
  misses is never masked in the first place (same as today). A tier-1 face
  that fails the 0.45 match stays masked, so the error fails closed. At P3,
  every detected face is restored.
* **The ML token is still the trust boundary** (ADR 0009, "Honest threat
  model"). The service-role web route is what enforces membership and level.
* **The old reveal flow is unchanged.** 4-eyes reveal jobs remain for
  exporting evidence outside a case.
* **Every request renders again.** The ML level view has no cache, so each
  browser Range request decrypts, masks and encodes the clip again. The player
  uses `preload="none"`. A short-lived cache keyed by evidence and level is
  the obvious next step.
* **Moving targets at P1/P2 can flicker.** Matching runs every 10 frames, as
  in reveal jobs, so a fast-moving target can be masked between matches.
* **Memberships are not in the backup.** `incident_members` and
  `is_privacy_officer` are excluded from the backup ZIP; `privacy_level` is
  included.
* **Deployment order:** apply the migration first, then deploy ML, then web.
  Regenerate the types after the migration.
