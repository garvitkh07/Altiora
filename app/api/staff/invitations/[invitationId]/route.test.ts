import { beforeEach, describe, expect, it, vi } from "vitest";

const authGetUserMock = vi.hoisted(() => vi.fn());
const rpcMock = vi.hoisted(() => vi.fn());

const createSupabaseServerClientMock = vi.hoisted(() =>
  vi.fn(async () => ({ auth: { getUser: authGetUserMock } })),
);
const createSupabaseStaffAdminClientMock = vi.hoisted(() =>
  vi.fn(() => ({ rpc: rpcMock })),
);

vi.mock("@/lib/supabase/server", () => ({
  createSupabaseServerClient: createSupabaseServerClientMock,
}));
vi.mock("@/lib/supabase/staff-admin", () => ({
  createSupabaseStaffAdminClient: createSupabaseStaffAdminClientMock,
}));

vi.mock("server-only", () => ({}));

import { DELETE } from "./route";

const actorId = "20000000-0000-4000-8000-000000000001";
const invitationId = "30000000-0000-4000-8000-000000000003";

function request(method = "DELETE", headers: Record<string, string> = {}) {
  return new Request(`http://localhost/api/staff/invitations/${invitationId}`, {
    method,
    headers: {
      "Content-Type": "application/json",
      Origin: "http://localhost",
      Host: "localhost",
      ...headers,
    },
  });
}

async function responseBody(response: Response) {
  return (await response.json()) as Record<string, unknown>;
}

describe("DELETE /api/staff/invitations/[invitationId]", () => {
  beforeEach(() => {
    authGetUserMock.mockReset();
    rpcMock.mockReset();
    createSupabaseServerClientMock.mockClear();
    createSupabaseStaffAdminClientMock.mockClear();

    authGetUserMock.mockResolvedValue({
      data: { user: { id: actorId, email: "owner@example.com" } },
      error: null,
    });
  });

  it("returns 401 when unauthenticated", async () => {
    authGetUserMock.mockResolvedValue({ data: { user: null }, error: null });

    const response = await DELETE(request(), {
      params: Promise.resolve({ invitationId }),
    });

    expect(response.status).toBe(401);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 403 for cross-origin mutations", async () => {
    const crossRequest = new Request(
      `http://localhost/api/staff/invitations/${invitationId}`,
      {
        method: "DELETE",
        headers: {
          "Content-Type": "application/json",
          Origin: "http://evil.example",
          Host: "localhost",
        },
      },
    );

    const response = await DELETE(crossRequest, {
      params: Promise.resolve({ invitationId }),
    });

    expect(response.status).toBe(403);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 415 for incorrect content type", async () => {
    const badTypeRequest = new Request(
      `http://localhost/api/staff/invitations/${invitationId}`,
      {
        method: "DELETE",
        headers: {
          "Content-Type": "text/plain",
          Origin: "http://localhost",
          Host: "localhost",
        },
      },
    );

    const response = await DELETE(badTypeRequest, {
      params: Promise.resolve({ invitationId }),
    });

    expect(response.status).toBe(415);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 400 for invalid invitation id", async () => {
    const response = await DELETE(request(), {
      params: Promise.resolve({ invitationId: "not-a-uuid" }),
    });

    expect(response.status).toBe(400);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 200 on successful revoke", async () => {
    const revokedAt = "2026-11-03T12:00:00.000Z";
    rpcMock.mockResolvedValue({
      data: [
        {
          invitation_id: invitationId,
          status: "REVOKED",
          revoked_at: revokedAt,
        },
      ],
      error: null,
    });

    const response = await DELETE(request(), {
      params: Promise.resolve({ invitationId }),
    });
    const body = await responseBody(response);

    expect(response.status).toBe(200);
    expect(body).toEqual({
      invitationId,
      status: "REVOKED",
      revokedAt,
    });
    expect(rpcMock).toHaveBeenCalledWith(
      "revoke_staff_invitation",
      expect.objectContaining({
        p_actor_user_id: actorId,
        p_invitation_id: invitationId,
      }),
    );
  });

  it("returns 403 when non-owner attempts revoke", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "42501", message: "permission denied" },
    });

    const response = await DELETE(request(), {
      params: Promise.resolve({ invitationId }),
    });

    expect(response.status).toBe(403);
  });

  it("returns 404 when invitation is not found", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "P0001", message: "not found" },
    });

    const response = await DELETE(request(), {
      params: Promise.resolve({ invitationId }),
    });

    expect(response.status).toBe(404);
  });
});
