import { NextResponse } from "next/server";
import { z } from "zod";

import { createSupabaseServerClient } from "@/lib/supabase/server";

export const runtime = "nodejs";

const statusSchema = z
  .object({
    status: z.enum(["new", "preparing", "ready", "completed", "cancelled"]),
    expected_status: z.enum(["new", "preparing", "ready", "completed", "cancelled"]),
    cancellation_reason: z.string().max(500).optional(),
  })
  .strict();

const statusMap = {
  new: "NEW",
  preparing: "PREPARING",
  ready: "READY",
  completed: "SERVED",
  cancelled: "CANCELLED",
} as const;

type DatabaseOrderStatus = (typeof statusMap)[keyof typeof statusMap];

type RouteContext = {
  params: Promise<{
    orderId: string;
  }>;
};

function errorResponse(error: string, status: number, details?: unknown) {
  return NextResponse.json({ error, message: error, ...(details ? { details } : {}) }, { status });
}

function databaseErrorCode(error: unknown) {
  return error && typeof error === "object" && "code" in error && typeof error.code === "string"
    ? error.code
    : null;
}

export async function PATCH(request: Request, { params }: RouteContext) {
  const { orderId } = await params;

  if (!z.string().uuid().safeParse(orderId).success) {
    return errorResponse("A valid order ID is required", 400);
  }

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return errorResponse("Request body must be valid JSON", 400);
  }

  const parsed = statusSchema.safeParse(body);
  if (!parsed.success) {
    return errorResponse("Invalid order status", 400, parsed.error.issues);
  }

  try {
    const supabase = await createSupabaseServerClient();
    const {
      data: { user },
      error: userError,
    } = await supabase.auth.getUser();

    if (userError) {
      return errorResponse("Your staff session could not be verified", 401);
    }

    if (!user) {
      return errorResponse("Staff authentication is required", 401);
    }

    const nextStatus = statusMap[parsed.data.status] as DatabaseOrderStatus;
    const expectedStatus = statusMap[parsed.data.expected_status] as DatabaseOrderStatus;
    const { data: transitionRows, error } = await supabase.rpc("transition_order_status", {
      p_order_id: orderId,
      p_expected_status: expectedStatus,
      p_next_status: nextStatus,
      p_cancellation_reason: parsed.data.cancellation_reason ?? null,
    });

    if (error) {
      const code = databaseErrorCode(error);

      if (code === "P0002") {
        return errorResponse("Order not found or not accessible", 404);
      }

      if (code === "P0005") {
        return errorResponse("A cancellation reason is required", 400);
      }

      if (code === "P0003" || code === "P0004") {
        return errorResponse("That order status transition is not allowed", 409);
      }

      if (code === "P0001") {
        return errorResponse("That order status transition is not allowed", 409);
      }

      if (code === "P0006" || code === "42501") {
        return errorResponse("You do not have permission to change this order", 403);
      }

      throw error;
    }

    const data = Array.isArray(transitionRows) ? transitionRows[0] : null;
    if (!data) {
      return errorResponse("Order not found or not accessible", 404);
    }

    return NextResponse.json({
      order_id: data.order_id,
      order_number: data.order_number,
      status: data.status,
      total_amount: Number(data.total_amount),
      cancelled_at: data.cancelled_at ?? null,
      cancellation_reason: data.cancellation_reason ?? null,
      orderId: data.order_id,
      order: {
        id: data.order_id,
        order_number: data.order_number,
        status: data.status,
        total_amount: Number(data.total_amount),
        cancelled_at: data.cancelled_at ?? null,
        cancellation_reason: data.cancellation_reason ?? null,
      },
    });
  } catch (error) {
    return errorResponse("The order status could not be updated", 500);
  }
}
