/**
 * Phase 1 permission vocabulary.
 *
 * These keys are intentionally finite and are mirrored by the database-backed
 * permission_catalog table. Callers must use these typed values rather than
 * accepting arbitrary permission strings from a browser.
 */
export const STAFF_ROLES = ["OWNER", "MANAGER", "STAFF"] as const;

export type StaffRole = (typeof STAFF_ROLES)[number];

export const OPERATIONAL_PERMISSION_KEYS = [
  "orders.view",
  "orders.status.advance",
  "orders.cancel",
  "menu.view",
  "menu.manage",
  "menu.price.manage",
  "tables.manage",
  "qr.manage",
  "staff.view",
  "staff.invite",
  "staff.deactivate",
  "audit.view",
] as const;

export type OperationalPermission =
  (typeof OPERATIONAL_PERMISSION_KEYS)[number];

/**
 * Reserved for later authorization phases. These keys are catalogue entries
 * for documentation and migration parity only; they are never grantable or
 * effective in Phase 1.
 */
export const RESERVED_PERMISSION_KEYS = [
  "restaurant.settings.manage",
  "staff.role.manage",
  "permissions.manage",
  "ownership.transfer",
  "orders.status.override",
  "audit.admin",
] as const;

export type ReservedPermission = (typeof RESERVED_PERMISSION_KEYS)[number];

export type PermissionKey = OperationalPermission | ReservedPermission;

export const ROLE_DEFAULT_PERMISSIONS: Readonly<
  Record<StaffRole, readonly OperationalPermission[]>
> = {
  OWNER: OPERATIONAL_PERMISSION_KEYS,
  MANAGER: OPERATIONAL_PERMISSION_KEYS,
  STAFF: ["orders.view", "orders.status.advance"],
};

export const PERMISSION_DEPENDENCIES: Readonly<
  Partial<Record<OperationalPermission, readonly OperationalPermission[]>>
> = {
  "orders.status.advance": ["orders.view"],
  "orders.cancel": ["orders.view"],
  "menu.manage": ["menu.view"],
  "menu.price.manage": ["menu.view", "menu.manage"],
  "staff.invite": ["staff.view"],
  "staff.deactivate": ["staff.view"],
};

export function isStaffRole(value: unknown): value is StaffRole {
  return (
    typeof value === "string" &&
    (STAFF_ROLES as readonly string[]).includes(value)
  );
}

export function isOperationalPermission(
  value: unknown,
): value is OperationalPermission {
  return (
    typeof value === "string" &&
    (OPERATIONAL_PERMISSION_KEYS as readonly string[]).includes(value)
  );
}
