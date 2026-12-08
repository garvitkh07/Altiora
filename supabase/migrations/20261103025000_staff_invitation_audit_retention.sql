-- M5.1: staff invitation audit-history retention.
--
-- Audit events are append-only history. Historical identifiers are immutable
-- references rather than live foreign keys: deleting an invitation, restaurant,
-- or membership must not cascade into, or null out, the audit record.

-- ---------------------------------------------------------------------------
-- Remove live foreign keys from historical identifiers
-- ---------------------------------------------------------------------------

alter table public.staff_invitation_events
  drop constraint if exists staff_invitation_events_invitation_id_fkey,
  drop constraint if exists staff_invitation_events_restaurant_id_fkey,
  drop constraint if exists staff_invitation_events_actor_membership_id_fkey;

-- ---------------------------------------------------------------------------
-- Document the retained historical references
-- ---------------------------------------------------------------------------

comment on column public.staff_invitation_events.invitation_id is
  'Immutable historical reference to the staff invitation that produced this event. Retained even if the invitation row is deleted; not enforced as a live foreign key.';

comment on column public.staff_invitation_events.restaurant_id is
  'Immutable historical reference to the restaurant in which this event occurred. Retained even if the restaurant row is deleted; not enforced as a live foreign key.';

comment on column public.staff_invitation_events.actor_membership_id is
  'Immutable historical reference to the membership that performed this event. Retained even if the membership row is deleted; not enforced as a live foreign key.';

-- ---------------------------------------------------------------------------
-- Reassert least-privilege access for append-only audit storage
-- ---------------------------------------------------------------------------

alter table public.staff_invitation_events enable row level security;
revoke all on public.staff_invitation_events from public, anon, authenticated, service_role;
