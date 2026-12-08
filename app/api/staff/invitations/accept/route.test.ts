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

import { POST } from "./route";

const actorId = "20000000-0000-4000-8000-000000000001";
const validToken = "a".repeat(43);

function jsonRequest(body: unknown, headers: Record<string, string> = {}) {
  return new Request("http://localhost/api/staff/invitations/accept", {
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

async function responseBody(response: Response) {
  return (await response.json()) as Record<string, unknown>;
}

describe("POST /api/staff/invitations/accept", () => {
  beforeEach(() => {
    authGetUserMock.mockReset();
    rpcMock.mockReset();
    createSupabaseServerClientMock.mockClear();
    createSupabaseStaffAdminClientMock.mockClear();

    authGetUserMock.mockResolvedValue({
      data: { user: { id: actorId, email: "user@example.com" } },
      error: null,
    });
  });

  it("returns 401 when unauthenticated", async () => {
    authGetUserMock.mockResolvedValue({ data: { user: null }, error: null });

    const response = await POST(jsonRequest({ token: validToken }));

    expect(response.status).toBe(401);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 403 for cross-origin mutations", async () => {
    const request = new Request("http://localhost/api/staff/invitations/accept", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Origin: "http://evil.example",
        Host: "localhost",
      },
      body: JSON.stringify({ token: validToken }),
    });

    const response = await POST(request);

    expect(response.status).toBe(403);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 415 for incorrect content type", async () => {
    const request = new Request("http://localhost/api/staff/invitations/accept", {
      method: "POST",
      headers: {
        "Content-Type": "text/plain",
        Origin: "http://localhost",
        Host: "localhost",
      },
      body: JSON.stringify({ token: validToken }),
    });

    const response = await POST(request);

    expect(response.status).toBe(415);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 400 for malformed tokens", async () => {
    const response = await POST(jsonRequest({ token: "short" }));
    const body = await responseBody(response);

    expect(response.status).toBe(400);
    expect(JSON.stringify(body)).not.toContain("secret");
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 429 when rate limited", async () => {
    rpcMock.mockRejectedValue({
      code: "P0001",
      message: "Acceptance rate limit exceeded",
    });

    const response = await POST(jsonRequest({ token: validToken }));
    const body = await responseBody(response);

    expect(response.status).toBe(429);
    expect(body).not.toContain("invitation");
  });

  it("returns a generic 410 for expired invitations", async () => {
    rpcMock
      .mockResolvedValueOnce({ data: 1, error: null }) // record attempt
      .mockRejectedValueOnce({ code: "P0001", message: "Staff invitation has expired" });

    const response = await POST(jsonRequest({ token: validToken }));
    const body = await responseBody(response);

    expect(response.status).toBe(410);
    expect(body).toEqual({
      error: "This invitation is no longer available",
      message: "This invitation is no longer available",
    });
    expect(JSON.stringify(body)).not.toContain("expired");
  });

  it("returns a generic 409 for replayed invitations", async () => {
    rpcMock
      .mockResolvedValueOnce({ data: 2, error: null })
      .mockRejectedValueOnce({
        code: "P0001",
        message: "Invitation has already been accepted",
      });

    const response = await POST(jsonRequest({ token: validToken }));
    const body = await responseBody(response);

    expect(response.status).toBe(409);
    expect(body).toEqual({
      error: "This invitation is no longer available",
      message: "This invitation is no longer available",
    });
  });

  it("returns 200 with membership details on success", async () => {
    const membershipId = "40000000-0000-4000-8000-000000000004";
    const restaurant = "50000000-0000-4000-8000-000000000005";

    rpcMock
      .mockResolvedValueOnce({ data: 3, error: null }) // record attempt
      .mockResolvedValueOnce({
        data: [
          {
            membership_id: membershipId,
            restaurant_id: restaurant,
            role: "STAFF",
          },
        ],
        error: null,
      })
      .mockResolvedValueOnce({ data: null, error: null }); // resolve attempt

    const response = await POST(jsonRequest({ token: validToken }));
    const body = await responseBody(response);

    expect(response.status).toBe(200);
    expect(body).toEqual({
      membershipId,
      restaurantId: restaurant,
      role: "STAFF",
    });
  });

  it("does not reveal database errors", async () => {
    rpcMock
      .mockResolvedValueOnce({ data: 4, error: null })
      .mockRejectedValueOnce({
        code: "XX000",
        message: "secret database detail",
        details: "private details",
      });

    const response = await POST(jsonRequest({ token: validToken }));
    const body = await responseBody(response);

    expect(response.status).toBe(400);
    expect(JSON.stringify(body)).not.toContain("secret database");
    expect(JSON.stringify(body)).not.toContain("private details");
  });
});
