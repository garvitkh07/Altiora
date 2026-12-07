import { describe, expect, it } from "vitest";

import {
  OPERATIONAL_PERMISSION_KEYS,
  PERMISSION_DEPENDENCIES,
  RESERVED_PERMISSION_KEYS,
  ROLE_DEFAULT_PERMISSIONS,
  isOperationalPermission,
  isStaffRole,
} from "./permissions";

describe("Phase 1 permission catalogue", () => {
  it("keeps the operational catalogue finite and exact", () => {
    expect(OPERATIONAL_PERMISSION_KEYS).toEqual([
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
    ]);
    expect(new Set(OPERATIONAL_PERMISSION_KEYS).size).toBe(
      OPERATIONAL_PERMISSION_KEYS.length,
    );
  });

  it("documents reserved keys without treating them as operational", () => {
    expect(RESERVED_PERMISSION_KEYS).toEqual([
      "restaurant.settings.manage",
      "staff.role.manage",
      "permissions.manage",
      "ownership.transfer",
      "orders.status.override",
      "audit.admin",
    ]);
    expect(
      RESERVED_PERMISSION_KEYS.some((permission) =>
        (OPERATIONAL_PERMISSION_KEYS as readonly string[]).includes(permission),
      ),
    ).toBe(false);
  });

  it("keeps role defaults and dependency edges explicit", () => {
    expect(ROLE_DEFAULT_PERMISSIONS.OWNER).toEqual(OPERATIONAL_PERMISSION_KEYS);
    expect(ROLE_DEFAULT_PERMISSIONS.MANAGER).toEqual(
      OPERATIONAL_PERMISSION_KEYS,
    );
    expect(ROLE_DEFAULT_PERMISSIONS.STAFF).toEqual([
      "orders.view",
      "orders.status.advance",
    ]);
    expect(PERMISSION_DEPENDENCIES).toEqual({
      "orders.status.advance": ["orders.view"],
      "orders.cancel": ["orders.view"],
      "menu.manage": ["menu.view"],
      "menu.price.manage": ["menu.view", "menu.manage"],
      "staff.invite": ["staff.view"],
      "staff.deactivate": ["staff.view"],
    });
  });

  it("rejects arbitrary role and permission strings", () => {
    expect(isStaffRole("OWNER")).toBe(true);
    expect(isStaffRole("ADMIN")).toBe(false);
    expect(isOperationalPermission("orders.view")).toBe(true);
    expect(isOperationalPermission("permissions.manage")).toBe(false);
    expect(isOperationalPermission("arbitrary.permission")).toBe(false);
  });
});
