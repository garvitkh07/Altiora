import { beforeEach, describe, expect, it, vi } from "vitest";

const getUserMock = vi.hoisted(() => vi.fn());
const rpcMock = vi.hoisted(() => vi.fn());
const createSupabaseServerClientMock = vi.hoisted(() =>
  vi.fn(async () => ({
    auth: { getUser: getUserMock },
    rpc: rpcMock,
  })),
);

vi.mock("server-only", () => ({}));
vi.mock("next/navigation", () => ({ redirect: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({
  createSupabaseServerClient: createSupabaseServerClientMock,
}));

import { getStaffAccess } from "./auth";

const user = {
  id: "60000000-0000-4000-8000-000000000001",
  aud: "authenticated",
  role: "authenticated",
  email: "staff@example.test",
};

const staffContext = {
  resolution_status: "ok",
  user_id: user.id,
  membership_id: "60000000-0000-4000-8000-000000000201",
  restaurant_id: "60000000-0000-4000-8000-000000000101",
  restaurant_name: "Auth Test Restaurant",
  currency: "INR",
  role: "STAFF",
  effective_permissions: ["orders.status.advance", "orders.view"],
};

describe("server-side staff context", () => {
  beforeEach(() => {
    getUserMock.mockReset();
    rpcMock.mockReset();
    createSupabaseServerClientMock.mockClear();
  });

  it("resolves only the verified RPC context and forwards explicit restaurant scope", async () => {
    getUserMock.mockResolvedValue({ data: { user }, error: null });
    rpcMock.mockResolvedValue({ data: [staffContext], error: null });

    const result = await getStaffAccess({
      restaurantId: "60000000-0000-4000-8000-000000000101",
    });

    expect(result).toEqual({
      ok: true,
      access: {
        user,
        membership: {
          id: staffContext.membership_id,
          restaurantId: staffContext.restaurant_id,
          role: "STAFF",
        },
        effectivePermissions: staffContext.effective_permissions,
        restaurant: {
          id: staffContext.restaurant_id,
          name: staffContext.restaurant_name,
          currency: staffContext.currency,
        },
      },
    });
    expect(rpcMock).toHaveBeenCalledWith("resolve_staff_context", {
      p_restaurant_id: "60000000-0000-4000-8000-000000000101",
    });
  });

  it("fails safely for an ambiguous context instead of selecting a membership", async () => {
    getUserMock.mockResolvedValue({ data: { user }, error: null });
    rpcMock.mockResolvedValue({
      data: [{ resolution_status: "ambiguous" }],
      error: null,
    });

    await expect(getStaffAccess()).resolves.toEqual({
      ok: false,
      errorCode: "ambiguous",
    });
  });

  it("rejects a database context that does not belong to the authenticated user", async () => {
    getUserMock.mockResolvedValue({ data: { user }, error: null });
    rpcMock.mockResolvedValue({
      data: [
        {
          ...staffContext,
          user_id: "60000000-0000-4000-8000-000000000099",
        },
      ],
      error: null,
    });

    await expect(getStaffAccess()).resolves.toEqual({
      ok: false,
      errorCode: "verification",
    });
  });
});
