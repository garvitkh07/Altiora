import { beforeEach, describe, expect, it, vi } from "vitest";

const authGetUserMock = vi.hoisted(() => vi.fn());
const rpcMock = vi.hoisted(() => vi.fn());
const createSupabaseServerClientMock = vi.hoisted(() =>
  vi.fn(async () => ({
    auth: { getUser: authGetUserMock },
    rpc: rpcMock,
  })),
);

vi.mock("@/lib/supabase/server", () => ({
  createSupabaseServerClient: createSupabaseServerClientMock,
}));

import { PATCH } from "./route";

const orderId = "10000000-0000-4000-8000-000000000401";

function requestWithBody(body: unknown) {
  return new Request(`http://localhost/api/orders/${orderId}/status`, {
    method: "PATCH",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}

async function responseBody(response: Response) {
  return (await response.json()) as Record<string, unknown>;
}

describe("PATCH /api/orders/[orderId]/status", () => {
  beforeEach(() => {
    authGetUserMock.mockReset();
    rpcMock.mockReset();
    createSupabaseServerClientMock.mockClear();
    authGetUserMock.mockResolvedValue({
      data: { user: { id: "20000000-0000-4000-8000-000000000001" } },
      error: null,
    });
  });

  it("requires the expected current status", async () => {
    const response = await PATCH(
      requestWithBody({ status: "preparing" }),
      { params: Promise.resolve({ orderId }) },
    );

    expect(response.status).toBe(400);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("returns 401 when the staff session is unauthenticated", async () => {
    authGetUserMock.mockResolvedValue({ data: { user: null }, error: null });

    const response = await PATCH(
      requestWithBody({ status: "preparing", expected_status: "new" }),
      { params: Promise.resolve({ orderId }) },
    );

    expect(response.status).toBe(401);
    expect(rpcMock).not.toHaveBeenCalled();
  });

  it("calls the protected transition RPC and returns the updated order", async () => {
    rpcMock.mockResolvedValue({
      data: [
        {
          order_id: orderId,
          order_number: "42",
          status: "PREPARING",
          total_amount: "25.00",
          cancelled_at: null,
          cancellation_reason: null,
        },
      ],
      error: null,
    });

    const response = await PATCH(
      requestWithBody({ status: "preparing", expected_status: "new" }),
      { params: Promise.resolve({ orderId }) },
    );
    const body = await responseBody(response);

    expect(response.status).toBe(200);
    expect(rpcMock).toHaveBeenCalledWith("transition_order_status", {
      p_order_id: orderId,
      p_expected_status: "NEW",
      p_next_status: "PREPARING",
      p_cancellation_reason: null,
    });
    expect(body).toMatchObject({
      order_id: orderId,
      order_number: "42",
      status: "PREPARING",
      total_amount: 25,
      order: { id: orderId, status: "PREPARING" },
    });
  });

  it("passes a cancellation reason to the RPC", async () => {
    rpcMock.mockResolvedValue({
      data: [
        {
          order_id: orderId,
          order_number: 42,
          status: "CANCELLED",
          total_amount: 25,
          cancelled_at: "2026-10-25T10:00:00.000Z",
          cancellation_reason: "Customer requested cancellation",
        },
      ],
      error: null,
    });

    const response = await PATCH(
      requestWithBody({
        status: "cancelled",
        expected_status: "preparing",
        cancellation_reason: "Customer requested cancellation",
      }),
      { params: Promise.resolve({ orderId }) },
    );

    expect(response.status).toBe(200);
    expect(rpcMock).toHaveBeenCalledWith("transition_order_status", {
      p_order_id: orderId,
      p_expected_status: "PREPARING",
      p_next_status: "CANCELLED",
      p_cancellation_reason: "Customer requested cancellation",
    });
  });

  it.each([
    ["P0002", 404, "Order not found or not accessible"],
    ["P0003", 409, "That order status transition is not allowed"],
    ["P0004", 409, "That order status transition is not allowed"],
    ["P0005", 400, "A cancellation reason is required"],
    ["P0006", 403, "You do not have permission to change this order"],
  ] as const)("maps database code %s to a safe HTTP response", async (code, status, message) => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code, message: "private database detail", details: "private details" },
    });

    const response = await PATCH(
      requestWithBody({ status: "preparing", expected_status: "new" }),
      { params: Promise.resolve({ orderId }) },
    );
    const body = await responseBody(response);

    expect(response.status).toBe(status);
    expect(body).toEqual({ error: message, message });
    expect(JSON.stringify(body)).not.toContain("private database");
  });

  it("does not expose unexpected database errors", async () => {
    rpcMock.mockResolvedValue({
      data: null,
      error: { code: "XX000", message: "secret database message" },
    });

    const response = await PATCH(
      requestWithBody({ status: "preparing", expected_status: "new" }),
      { params: Promise.resolve({ orderId }) },
    );
    const body = await responseBody(response);

    expect(response.status).toBe(500);
    expect(body).toEqual({
      error: "The order status could not be updated",
      message: "The order status could not be updated",
    });
    expect(JSON.stringify(body)).not.toContain("secret database");
  });
});
