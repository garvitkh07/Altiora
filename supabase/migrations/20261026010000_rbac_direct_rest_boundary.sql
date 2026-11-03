-- RBAC direct REST-boundary hardening.
--
-- Existing policies protected several tables by tenant membership alone. The
-- effective-permission resolver already exists and is security-definer backed,
-- so use it from RLS policies rather than trusting hidden UI controls.
--
-- This migration intentionally disables direct restaurant settings and
-- membership deletion/role-update paths that do not have a safe permission-
-- aware application workflow. The protected RPCs remain the supported paths for
-- order creation and order-status transitions.

create or replace function public.enforce_menu_item_price_permission()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'UPDATE'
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

drop trigger if exists menu_items_price_permission_check on public.menu_items;

create trigger menu_items_price_permission_check
before update of price, original_price on public.menu_items
for each row execute function public.enforce_menu_item_price_permission();

-- Restaurant metadata is only directly readable by an authenticated caller
-- with an operational permission relevant to that tenant. No direct settings
-- mutation path is retained; a future settings RPC can define its own contract.
drop policy if exists restaurants_manager_manage on public.restaurants;
drop policy if exists restaurants_member_read on public.restaurants;

create policy restaurants_member_read
on public.restaurants for select
to authenticated
using (
  public.has_effective_permission(id, 'menu.view')
  or public.has_effective_permission(id, 'orders.view')
  or public.has_effective_permission(id, 'staff.view')
  or public.has_effective_permission(id, 'tables.manage')
  or public.has_effective_permission(id, 'qr.manage')
);

-- Orders and order items are tenant-scoped and require effective order view.
drop policy if exists orders_member_select on public.orders;

create policy orders_member_select
on public.orders for select
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'orders.view')
);

drop policy if exists order_items_member_select on public.order_items;

create policy order_items_member_select
on public.order_items for select
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'orders.view')
);

-- Categories expose menu structure and are managed only with menu.manage.
drop policy if exists categories_member_manage on public.categories;

create policy categories_member_read
on public.categories for select
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'menu.view')
);

create policy categories_member_insert
on public.categories for insert
to authenticated
with check (
  public.has_effective_permission(restaurant_id, 'menu.manage')
);

create policy categories_member_update
on public.categories for update
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'menu.manage')
)
with check (
  public.has_effective_permission(restaurant_id, 'menu.manage')
);

create policy categories_member_delete
on public.categories for delete
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'menu.manage')
);

-- Menu items require menu.view for reads and menu.manage for ordinary writes.
-- Inserts also establish a price, so menu.price.manage is required at insert
-- time. Existing prices are protected separately by the trigger above.
drop policy if exists menu_items_member_manage on public.menu_items;

create policy menu_items_member_read
on public.menu_items for select
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'menu.view')
);

create policy menu_items_member_insert
on public.menu_items for insert
to authenticated
with check (
  public.has_effective_permission(restaurant_id, 'menu.manage')
  and public.has_effective_permission(restaurant_id, 'menu.price.manage')
);

create policy menu_items_member_update
on public.menu_items for update
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'menu.manage')
)
with check (
  public.has_effective_permission(restaurant_id, 'menu.manage')
);

create policy menu_items_member_delete
on public.menu_items for delete
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'menu.manage')
);

-- Safe table metadata is useful to order viewers and table managers. QR tokens
-- remain unavailable through direct table access and QR administration remains
-- outside the current direct-write surface.
drop policy if exists restaurant_tables_member_metadata_read
  on public.restaurant_tables;

create policy restaurant_tables_member_metadata_read
on public.restaurant_tables for select
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'orders.view')
  or public.has_effective_permission(restaurant_id, 'tables.manage')
  or public.has_effective_permission(restaurant_id, 'qr.manage')
);

-- Membership reads allow a user to inspect only their own membership unless
-- staff.view is effective for the tenant. Direct role changes and deletion are
-- intentionally removed; staff invitation is limited to STAFF rows and
-- deactivation is limited to the is_active column.
drop policy if exists restaurant_members_read on public.restaurant_members;
drop policy if exists restaurant_members_owner_manage on public.restaurant_members;
drop policy if exists restaurant_members_manager_insert on public.restaurant_members;
drop policy if exists restaurant_members_manager_update on public.restaurant_members;
drop policy if exists restaurant_members_manager_delete on public.restaurant_members;

create policy restaurant_members_self_or_staff_view
on public.restaurant_members for select
to authenticated
using (
  user_id = auth.uid()
  or public.has_effective_permission(restaurant_id, 'staff.view')
);

create policy restaurant_members_staff_invite
on public.restaurant_members for insert
to authenticated
with check (
  role = 'STAFF'
  and is_active
  and public.has_effective_permission(restaurant_id, 'staff.invite')
);

create policy restaurant_members_staff_deactivate
on public.restaurant_members for update
to authenticated
using (
  public.has_effective_permission(restaurant_id, 'staff.deactivate')
)
with check (
  public.has_effective_permission(restaurant_id, 'staff.deactivate')
);

-- Remove broad direct mutation grants before adding only the constrained column
-- surfaces that have an explicit RLS/trigger contract.
revoke insert, update, delete on public.restaurants from authenticated;
revoke insert, update, delete on public.restaurant_members from authenticated;
revoke insert, update, delete on public.categories from authenticated;
revoke insert, update, delete on public.menu_items from authenticated;
revoke insert, update, delete on public.restaurant_tables from authenticated;

grant insert (
  restaurant_id,
  user_id,
  role,
  is_active
) on public.restaurant_members to authenticated;

grant update (is_active)
  on public.restaurant_members to authenticated;

grant insert (
  restaurant_id,
  name,
  description,
  sort_order,
  is_active
) on public.categories to authenticated;

grant update (
  name,
  description,
  sort_order,
  is_active
) on public.categories to authenticated;

grant delete on public.categories to authenticated;

grant insert (
  restaurant_id,
  category_id,
  name,
  description,
  price,
  original_price,
  is_veg,
  is_available,
  image_url,
  allergens,
  sort_order
) on public.menu_items to authenticated;

grant update (
  category_id,
  name,
  description,
  price,
  original_price,
  is_veg,
  is_available,
  image_url,
  allergens,
  sort_order
) on public.menu_items to authenticated;

grant delete on public.menu_items to authenticated;
