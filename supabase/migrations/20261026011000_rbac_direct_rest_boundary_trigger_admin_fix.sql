-- Keep database-owner and transactional fixture maintenance paths usable while
-- enforcing menu price permissions for authenticated browser callers.
--
-- The direct REST boundary always carries auth.uid(). Local pgTAP fixtures and
-- migration maintenance run as the database owner without a JWT identity and
-- must continue to be able to prepare test data.

create or replace function public.enforce_menu_item_price_permission()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is not null
    and tg_op = 'UPDATE'
    and (
      new.price is distinct from old.price
      or new.original_price is distinct from old.original_price
    )
    and not public.has_effective_permission(
      old.restaurant_id,
      'menu.price.manage'
    ) then
    raise exception 'Menu price changes require menu.price.manage'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke all on function public.enforce_menu_item_price_permission()
  from public, anon, authenticated, service_role;
