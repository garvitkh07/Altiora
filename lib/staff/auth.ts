import "server-only";

import type { User } from "@supabase/supabase-js";
import { redirect } from "next/navigation";

import { SupabaseConfigurationError } from "@/lib/supabase/env";
import { createSupabaseServerClient } from "@/lib/supabase/server";

import { getStaffLoginPath, type StaffAuthErrorCode } from "./redirect";
import {
  isOperationalPermission,
  isStaffRole,
  type OperationalPermission,
  type StaffRole,
} from "./permissions";

export { STAFF_ROLES } from "./permissions";
export type { StaffRole } from "./permissions";

export interface StaffAccess {
  user: User;
  membership: {
    id: string;
    restaurantId: string;
    role: StaffRole;
  };
  effectivePermissions: OperationalPermission[];
  restaurant: {
    id: string;
    name: string;
    currency: string;
  };
}

export type StaffAccessResult =
  | { ok: true; access: StaffAccess }
  | { ok: false; errorCode: StaffAuthErrorCode };

type MembershipRow = {
  resolution_status?: unknown;
  user_id?: unknown;
  membership_id?: unknown;
  restaurant_id?: unknown;
  restaurant_name?: unknown;
  currency?: unknown;
  role?: unknown;
  effective_permissions?: unknown;
};

function failure(errorCode: StaffAuthErrorCode): StaffAccessResult {
  return { ok: false, errorCode };
}

function isSupabaseConfigurationError(error: unknown) {
  return error instanceof SupabaseConfigurationError;
}

function isOperationalPermissionList(
  value: unknown,
): value is OperationalPermission[] {
  if (!Array.isArray(value) || !value.every(isOperationalPermission)) {
    return false;
  }

  return new Set(value).size === value.length;
}

function isStaffContextRow(
  value: MembershipRow,
  userId: string,
): value is {
  resolution_status: "ok";
  user_id: string;
  membership_id: string;
  restaurant_id: string;
  restaurant_name: string;
  currency: string;
  role: StaffRole;
  effective_permissions: OperationalPermission[];
} {
  return (
    value.resolution_status === "ok" &&
    value.user_id === userId &&
    typeof value.membership_id === "string" &&
    typeof value.restaurant_id === "string" &&
    typeof value.restaurant_name === "string" &&
    typeof value.currency === "string" &&
    isStaffRole(value.role) &&
    isOperationalPermissionList(value.effective_permissions)
  );
}

/**
 * Resolves the signed-in user's staff membership without granting access for
 * authentication alone. This non-redirecting form is also useful to API
 * routes that need to return JSON rather than a navigation response.
 */
export async function getStaffAccess(options?: {
  restaurantId?: string | null;
}): Promise<StaffAccessResult> {
  let supabase: Awaited<ReturnType<typeof createSupabaseServerClient>>;

  try {
    supabase = await createSupabaseServerClient();
  } catch (error) {
    return failure(
      isSupabaseConfigurationError(error) ? "configuration" : "verification",
    );
  }

  try {
    const {
      data: { user },
      error: userError,
    } = await supabase.auth.getUser();

    if (userError || !user) {
      return failure("unauthenticated");
    }

    const { data: contextRows, error: contextError } = await supabase.rpc(
      "resolve_staff_context",
      {
        p_restaurant_id: options?.restaurantId ?? null,
      },
    );

    if (contextError) {
      return failure("verification");
    }

    const rows = Array.isArray(contextRows)
      ? (contextRows as MembershipRow[])
      : [];
    const context = rows[0];

    if (!context) {
      return failure("verification");
    }

    if (context.resolution_status !== "ok") {
      if (
        context.resolution_status === "unauthenticated" ||
        context.resolution_status === "unassigned" ||
        context.resolution_status === "inactive" ||
        context.resolution_status === "ambiguous"
      ) {
        return failure(context.resolution_status);
      }

      return failure("verification");
    }

    if (!isStaffContextRow(context, user.id)) {
      return failure("verification");
    }

    return {
      ok: true,
      access: {
        user,
        membership: {
          id: context.membership_id,
          restaurantId: context.restaurant_id,
          role: context.role,
        },
        effectivePermissions: context.effective_permissions,
        restaurant: {
          id: context.restaurant_id,
          name: context.restaurant_name,
          currency: context.currency,
        },
      },
    };
  } catch (error) {
    return failure(
      isSupabaseConfigurationError(error) ? "configuration" : "verification",
    );
  }
}

/**
 * Server-component guard for staff pages. `redirect` throws a framework
 * navigation response, so callers must invoke this before rendering.
 */
export async function requireStaffAccess(options?: {
  nextPath?: string | null;
  restaurantId?: string | null;
}): Promise<StaffAccess> {
  const result = await getStaffAccess({ restaurantId: options?.restaurantId });

  if (!result.ok) {
    redirect(getStaffLoginPath(result.errorCode, options?.nextPath));
  }

  return result.access;
}
