import { beforeEach, describe, expect, it, vi } from "vitest";

const authGetUserMock = vi.hoisted(() => vi.fn());
const rpcMock = vi.hoisted(() => vi.fn());
const sendInvitationMock = vi.hoisted(() => vi.fn());

const createSupabaseServerClientMock = vi.hoisted(() =>
  vi.fn(async () => ({ auth: { getUser: authGetUserMock } })),
);
const createSupabaseStaffAdminClientMock = vi.hoisted(() =>
  vi.fn(() => ({ rpc: rpcMock })),
);
const getStaffInvitationEmailAdapterMock = vi.hoisted(() =>
  vi.fn(() => ({ sendInvitation: sendInvitationMock })),
);

vi.mock("@/lib/supabase/server", () => ({
  createSupabaseServerClient: createSupabaseServerClientMock,
}));
vi.mock("@/lib/supabase/staff-admin", () => ({
  createSupabaseStaffAdminClient: createSupabaseStaffAdminClientMock,
}));
vi.mock("@/lib/staff/invitations/email", () => ({
  getStaffInvitationEmailAdapter: getStaffInvitationEmailAdapterMock,
}));

vi.mock("server-only", () => ({}));

import { GET, POST } from "./route";

const actorId = "20000000-0000-4000-8000-000000000001";
const restaurantId = "10000000-0000-4000-8000-000000000002";
const invitationId = "30000000-0000-4000-8000-000000000003";

function jsonRequest(body: unknown, headers: Record<string, string> = {}) {
  return new Request("http://localhost/api/staff/invitations", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Origin: "http://localhost",
      Host: "localhost",
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function getRequest(query = "") {
  return new Request(`http://localhost/api/staff/invitations${query}`, {
    method: "GET",
    headers: { Host: "localhost" },
  });
}

async function responseBody(response: Response) {
  return (await response.json()) as Record<string, unknown>;
}

describe("POST /api/staff/invitations", () => {
  beforeEach(() => {
    authGetUserMock.mockReset();
    rpcMock.mockReset();
    sendInvitationMock.mockReset();
    createSupabaseServerClientMock.mockClear();
    createSupabaseStaffAdminClientMock.mockClear();
    getStaffInvitationEmailAdapterMock.mockClear();

    authGetUserMock.mockResolvedValue({
      data: { user: { id: actorId, email: "owner@example.com" } },
      error: null,
    });
    sendInvitationMock.mockResolvedValue(undefined);
  });

  it("returns 401 when unauthenticated", async () => {
    authGetUserMock.mockResolvedValue({ data: { user: null }, error: null });

    const response = await POST(
      jsonRequest({
        restaurantId,
        email: "staff@example.com",
        role: "STAFF",
      }),
    );

    expect(response.status).toBe(401);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 403 for cross-origin mutations", async () => {
    const request = new Request("http://localhost/api/staff/invitations", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Origin: "http://evil.example",
        Host: "localhost",
      },
      body: JSON.stringify({
        restaurantId,
        email: "staff@example.com",
        role: "STAFF",
      }),
    });

    const response = await POST(request);

    expect(response.status).toBe(403);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 415 for incorrect content type", async () => {
    const request = new Request("http://localhost/api/staff/invitations", {
      method: "POST",
      headers: {
        "Content-Type": "text/plain",
        Origin: "http://localhost",
        Host: "localhost",
      },
      body: JSON.stringify({
        restaurantId,
        email: "staff@example.com",
        role: "STAFF",
      }),
    });

    const response = await POST(request);

    expect(response.status).toBe(415);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 400 for invalid payloads", async () => {
    const response = await POST(
      jsonRequest({
        restaurantId: "not-a-uuid",
        email: "bad",
        role: "OWNER",
        actorUserId: "attacker",
      }),
    );

    const body = await responseBody(response);

    expect(response.status).toBe(400);
    expect(body).not.toHaveProperty("invitationId");
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 201 with only invitationId and expiresAt on success", async () => {
    const expiresAt = "2026-11-04T00:00:00.000Z";
    rpcMock.mockResolvedValue({
      data: [
        {
          invitation_id: invitationId,
          restaurant_id: restaurantId,
          email_normalized: "staff@example.com",
          role: "STAFF",
          expires_at: expiresAt,
        },
      ],
      error: null,
    });

    const response = await POST(
      jsonRequest({
        restaurantId,
        email: "Staff@Example.com",
        role: "STAFF",
      }),
    );
    const body = await responseBody(response);

    expect(response.status).toBe(201);
    expect(body).toEqual({ invitationId, expiresAt });
    expect(Object.keys(body).sort()).toEqual(["expiresAt", "invitationId"]);
    expect(JSON.stringify(body)).not.toMatch(/token|hash|invitationUrl/i);
    expect(rpcMock).toHaveBeenCalledWith(
      "create_staff_invitation",
      expect.objectContaining({
        p_actor_user_id: actorId,
        p_restaurant_id: restaurantId,
        p_email_normalized: "staff@example.com",
        p_role: "STAFF",
      }),
    );
    expect(sendInvitationMock).toHaveBeenCalled();
  });

  it("returns 403 when a MANAGER invites a MANAGER", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "42501", message: "permission denied" },
    });

    const response = await POST(
      jsonRequest({
        restaurantId,
        email: "manager@example.com",
        role: "MANAGER",
      }),
    );

    expect(response.status).toBe(403);
  });

  it("returns 403 when STAFF attempts creation", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "42501", message: "permission denied" },
    });

    const response = await POST(
      jsonRequest({
        restaurantId,
        email: "staff@example.com",
        role: "STAFF",
      }),
    );

    expect(response.status).toBe(403);
  });

  it("compensates and returns 502 when email delivery fails", async () => {
    const consoleSpy = vi.spyOn(console, "info").mockImplementation(() => {});
    const consoleLogSpy = vi.spyOn(console, "log").mockImplementation(() => {});

    rpcMock
      .mockResolvedValueOnce({
        data: [
          {
            invitation_id: invitationId,
            restaurant_id: restaurantId,
            email_normalized: "staff@example.com",
            role: "STAFF",
            expires_at: "2026-11-04T00:00:00.000Z",
          },
        ],
        error: null,
      })
      .mockResolvedValueOnce({ data: null, error: null });

    sendInvitationMock.mockRejectedValue(new Error("SMTP connection refused"));

    const response = await POST(
      jsonRequest({
        restaurantId,
        email: "staff@example.com",
        role: "STAFF",
      }),
    );
    const body = await responseBody(response);

    expect(response.status).toBe(502);
    expect(body).not.toHaveProperty("invitationId");
    expect(rpcMock).toHaveBeenCalledWith(
      "compensate_staff_invitation_email_failure",
      expect.objectContaining({
        p_actor_user_id: actorId,
        p_invitation_id: invitationId,
      }),
    );

    const serializedConsole = JSON.stringify([
      ...consoleSpy.mock.calls,
      ...consoleLogSpy.mock.calls,
    ]);
    expect(serializedConsole).not.toContain("token=");
    expect(serializedConsole).not.toContain("invitationUrl");

    consoleSpy.mockRestore();
    consoleLogSpy.mockRestore();
  });
});

describe("GET /api/staff/invitations", () => {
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

    const response = await GET(getRequest(`?restaurantId=${restaurantId}`));

    expect(response.status).toBe(401);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 400 for invalid restaurant id", async () => {
    const response = await GET(getRequest("?restaurantId=not-a-uuid"));

    expect(response.status).toBe(400);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 403 when STAFF lists invitations", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "42501", message: "permission denied" },
    });

    const response = await GET(getRequest(`?restaurantId=${restaurantId}`));

    expect(response.status).toBe(403);
  });

  it("returns invitations for authorized actors", async () => {
    rpcMock.mockResolvedValue({
      data: [
        {
          invitation_id: invitationId,
          email_normalized: "staff@example.com",
          role: "STAFF",
          status: "PENDING",
          created_at: "2026-11-03T00:00:00.000Z",
          expires_at: "2026-11-05T00:00:00.000Z",
          revoked_at: null,
        },
      ],
      error: null,
    });

    const response = await GET(getRequest(`?restaurantId=${restaurantId}`));
    const body = await responseBody(response);

    expect(response.status).toBe(200);
    expect(body).toMatchObject({
      invitations: [
        {
          invitationId,
          emailNormalized: "staff@example.com",
          role: "STAFF",
          status: "PENDING",
        },
      ],
    });
    expect(rpcMock).toHaveBeenCalledWith(
      "list_staff_invitations",
      expect.objectContaining({
        p_actor_user_id: actorId,
        p_restaurant_id: restaurantId,
      }),
    );
  });

  it("prevents access to another restaurant's invitations", async () => {
    const otherRestaurantId = "99999999-0000-4000-8000-000000000099";
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "42501", message: "permission denied" },
    });

    const response = await GET(getRequest(`?restaurantId=${otherRestaurantId}`));

    expect(response.status).toBe(403);
    expect(rpcMock).toHaveBeenCalledWith(
      "list_staff_invitations",
      expect.objectContaining({ p_restaurant_id: otherRestaurantId }),
    );
  });
});
