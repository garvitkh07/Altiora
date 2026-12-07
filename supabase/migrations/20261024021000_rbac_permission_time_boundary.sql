-- Permit an override to be revoked at its creation timestamp.
--
-- current_timestamp is transaction-stable. A create-and-revoke sequence in one
-- transaction can therefore legitimately produce revoked_at = created_at. The
-- generated [) range is empty at that boundary, so it does not overlap a
-- replacement created at the same instant.

alter table public.restaurant_member_permission_overrides
  drop constraint if exists restaurant_member_permission_overrides_check1;

alter table public.restaurant_member_permission_overrides
  add constraint restaurant_member_permission_overrides_revoked_at_check
  check (revoked_at is null or revoked_at >= created_at);
