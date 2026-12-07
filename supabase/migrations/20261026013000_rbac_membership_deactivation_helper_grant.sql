-- RLS policy execution grant for the membership deactivation predicate.
--
-- PostgreSQL evaluates policy helper calls with the caller's EXECUTE privilege
-- check. The helper returns only a boolean and remains unavailable to anon,
-- public, and service_role callers.

revoke all on function public.can_deactivate_restaurant_member(uuid)
  from public, anon, service_role;

grant execute on function public.can_deactivate_restaurant_member(uuid)
  to authenticated;
