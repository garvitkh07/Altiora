# Altiora — P0 Readiness Audit Status

**Snapshot date:** 2026-12-13  
**Repository:** `garvitkh07/Altiora`  
**Baseline branch:** `main`  
**Baseline commit:** `79dbfb0daff0816b385c870b22c5df3a9a89c7ea`  
**Audit phase:** P0.2 — readiness review  
**Current verdict:** **P0.3 NOT READY**

> This is a documentation-only progress snapshot. It records repository facts and the findings from the P0.2.5–P0.2.8 read-only audit cycle. It does not implement, approve, or deploy the proposed cancellation or handoff designs.

## 1. Repository baseline

The current `main` head is commit `79dbfb0`, the merge commit for PR #2. The current repository already includes the two merged security milestones below.

| Milestone | Status | Evidence |
|---|---|---|
| RBAC direct REST membership-boundary hardening | Merged | [PR #1](https://github.com/garvitkh07/Altiora/pull/1), merge commit `610e5e736d3bdea5f6314891e69f2585132c135c` |
| Secure staff invitation system | Merged | [PR #2](https://github.com/garvitkh07/Altiora/pull/2), merge commit `79dbfb0daff0816b385c870b22c5df3a9a89c7ea` |

PR #2's description reports 134 Vitest tests, 477 database assertions, TypeScript checks, ESLint, production build, and npm audit passing at merge time. It also states that local Mailpit SMTP delivery was verified and production email-provider integration remains outstanding. These are PR-reported results; this status document does not claim to have rerun them.

## 2. Current database authorization baseline

The current role enum contains:

- `OWNER`
- `MANAGER`
- `STAFF`

The RBAC foundation migration seeds 12 operational permission keys and 6 reserved (non-operational) keys. Current role defaults are:

| Role | Current default permissions |
|---|---:|
| OWNER | 12 operational permissions |
| MANAGER | 12 operational permissions |
| STAFF | 2 permissions: `orders.view`, `orders.status.advance` |

The permission catalogue and role mappings are defined in `supabase/migrations/20261024010000_rbac_permission_foundation.sql`; the TypeScript vocabulary is in `lib/staff/permissions.ts`. The reserved permission keys are not SQLSTATE values.

### Current order transition behavior

The current `public.transition_order_status()` function is defined in `supabase/migrations/20261025010000_order_status_rbac_enforcement.sql`.

It derives the user from `auth.uid()`, locks the order row, checks active membership in the order's restaurant, validates the expected status, and checks the relevant effective permission inside the database function.

Current allowed transitions in the RPC:

| Transition | Current permission |
|---|---|
| `NEW → PREPARING` | `orders.status.advance` |
| `PREPARING → READY` | `orders.status.advance` |
| `READY → SERVED` | `orders.status.advance` |
| `NEW → CANCELLED` | `orders.cancel` plus a non-empty reason |
| `PREPARING → CANCELLED` | `orders.cancel` plus a non-empty reason |
| `READY → CANCELLED` | `orders.cancel` plus a non-empty reason |

Consequences:

- A legacy STAFF membership with its default `orders.status.advance` permission can currently perform `READY → SERVED`.
- The current cancellation RPC does **not** implement a request/approval workflow. Post-preparation cancellation is currently governed by `orders.cancel` and a reason.
- The database revokes direct table-level and column-level UPDATE privileges on `public.orders` from `public`, `anon`, and `authenticated`; the status transition is performed through the authenticated RPC.
- A separate handoff-evidence requirement is not currently enforced by this RPC.

These are current-state facts, not approval of the future workflow.

## 3. P0.2.5–P0.2.8 audit progress

The P0.2.5, P0.2.6, P0.2.7, and P0.2.8 reviews were read-only audits. They did not add source code, migrations, tables, RPCs, or tests to the repository. Their proposed tests were not executed.

| Review | Progress recorded | Remaining assessment |
|---|---|---|
| P0.2.5 | Identified PostgreSQL syntax errors, incomplete cancellation/handoff schemas, migration-order problems, and decision-register drift. | NOT READY |
| P0.2.6 | Re-established that handoff tables/RPCs and cancellation-request storage were absent from the audited repository; confirmed the legacy STAFF `READY → SERVED` path and lack of cancellation approval enforcement. | NOT READY |
| P0.2.7 | Reconciled several current-state contradictions and corrected some SQLSTATE expectations. | NOT READY; proposed DDL/RPCs still contained invalid or incomplete SQL and authorization gaps. |
| P0.2.8 | Attempted a focused SQL/RPC rewrite and expanded the test matrix. | NOT READY; the proposed SQL still contains compilation-level errors and inconsistent authorization/design rules. |

### Outstanding technical blockers

1. **Cancellation schema is not implementation-ready.** The latest proposal still contains invalid enum syntax, a cross-table CHECK subquery, conflicting foreign-key deletion behavior, and incomplete audit/state constraints.
2. **Cancellation RPCs are not executable as written.** The proposals include data-modifying functions declared `STABLE`, missing or inconsistent columns/variables, unresolved actor authorization, invalid expressions, and incomplete state guards.
3. **Handoff schema is not implementation-ready.** The proposed design still has invalid enum/table-constraint syntax, incomplete event-link integrity, and unresolved database immutability/retention controls.
4. **Handoff RPC authorization is incomplete.** Actor identity derivation improved in the proposal, but effective granular permission checks and the approved actor-role policy are not complete. Proposed implementations must not trust caller-supplied actor identity.
5. **Direct `READY → SERVED` bypass must be addressed if handoff verification becomes mandatory.** API-route checks alone are insufficient because the authenticated database RPC is directly callable. The database transition path itself must enforce the approved handoff evidence.
6. **Permission mappings must be reconciled against the real catalogue.** Do not add invented permission keys or treat SQLSTATE values as permissions. Any new permission key needs explicit database and TypeScript mapping decisions.
7. **Permission-override creator identity and direct-write controls remain insufficiently verified.** The trigger, RLS policies, table grants, and write paths must be assessed together.
8. **The regression matrix is design-only.** The proposed tests remain NOT EXECUTED; expected outcomes and SQLSTATEs must be deterministic and tied to an exact approved policy.
9. **Migration dependencies must follow actual object dependencies.** Types precede columns, tables precede functions that reference them, and function grants follow function creation. Historical migrations must remain untouched.

## 4. Product decision register

The canonical file remains `docs/ALTIORA_OPEN_DECISIONS.md`. This status snapshot does not modify it.

| ID | Decision | Status to preserve for this audit |
|---|---|---|
| D-001 | Restaurant-only versus hotel/PMS scope | Conversation approval for restaurant-only first is recorded; the canonical decision document still shows OPEN and needs a controlled reconciliation. |
| D-004 | Service handoff verification | OPEN |
| D-005 | Kitchen cancellation rules | OPEN |
| D-011 | Operational role granularity | OPEN |
| D-015 | Audit retention and support access | OPEN |
| D-020 | Multi-membership dashboard selection | PARTIALLY VERIFIED; UX unresolved |

Do not treat a recommendation, SQL sketch, or existing implementation behavior as product-owner approval. D-020 must not be marked approved and should not block unrelated database security work.

## 5. Rules for the next implementation-readiness pass

Before any P0.3 implementation is approved:

- Validate every proposed DDL statement against PostgreSQL syntax and the actual repository schema.
- Provide complete PL/pgSQL functions with declared variables, correct volatility, identity resolution, authorization, locking, state checks, return behavior, and grants.
- Enforce authorization and mandatory workflow invariants inside the database boundary, not only in the Next.js route.
- Preserve legacy STAFF defaults unless an explicit deprecation decision is approved.
- Keep new operational roles and permission keys unapproved until D-011 is decided.
- Keep D-004 and D-005 unresolved until the handoff and cancellation policies are explicitly decided.
- Run the relevant database and application security tests only after the design has been accepted; report actual results, not proposed results.
- Append forward-only migrations. Do not rewrite historical migrations or perform a database reset.

## 6. Change scope of this GitHub update

This update is intended to publish the audit status and current engineering baseline only.

**No application code, SQL migration, schema, test, environment file, secret, or deployment configuration is changed by this document.** The P0.2.5–P0.2.8 proposed DDL and RPC snippets are not being copied into production migrations because they have not passed the required correctness and security review.
