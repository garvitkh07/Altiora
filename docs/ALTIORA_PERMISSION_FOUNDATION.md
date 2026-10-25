# Altiora Permission Foundation (RBAC Phase 1)

Phase 1 establishes a finite, database-backed permission vocabulary and a
server-side resolver. It does not add permission-management UI, mutation
endpoints, audit events, order lifecycle RPCs, or final grant lockdown.

## Operational permissions

These permissions are the only permissions that can be effective in Phase 1:

- `orders.view`
- `orders.status.advance`
- `orders.cancel`
- `menu.view`
- `menu.manage`
- `menu.price.manage`
- `tables.manage`
- `qr.manage`
- `staff.view`
- `staff.invite`
- `staff.deactivate`
- `audit.view`

## Reserved future permissions

The following keys are recorded for vocabulary and planning parity only. They
are not grantable and cannot become effective through the Phase 1 resolver:

- `restaurant.settings.manage`
- `staff.role.manage`
- `permissions.manage`
- `ownership.transfer`
- `orders.status.override`
- `audit.admin`

## Defaults and dependencies

- `OWNER` receives every operational permission. Owner defaults are authoritative
  and are not changed by overrides.
- `MANAGER` receives every operational permission listed above.
- `STAFF` receives only `orders.view` and `orders.status.advance`.
- `orders.status.advance`, `orders.cancel`, `menu.manage`, `menu.price.manage`,
  `staff.invite`, and `staff.deactivate` are resolved with their required
  dependencies in PostgreSQL, not only in the UI.

The TypeScript vocabulary lives in `lib/staff/permissions.ts`. PostgreSQL
stores the same finite vocabulary in `public.permission_catalog`, with role
defaults in `public.role_permissions` and dependency edges in
`public.permission_dependencies`.
