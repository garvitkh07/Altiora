import { NextResponse } from "next/server";

import {
  formatValidationIssues,
  normalizeCreateOrderInput,
  parseIdempotencyKey,
  parseCreateOrderInput,
} from "@/lib/orders/validation";

import { SupabaseConfigurationError } from "@/lib/supabase/env";
import { createSupabaseServerClient } from "@/lib/supabase/server";

export const runtime = "nodejs";

type OrderRpcRow = {
  order_id: string;
  order_number: number | string;
  status: string;
  total_amount: number | string;
  created_at: string;
  is_replay?: boolean;
  replayed?: boolean;
  rate_limited?: boolean;
  rejection_code?: string | null;
};

const idempotencyKeyError = "A valid Idempotency-Key header is required";
const idempotencyConflictError =
  "This checkout attempt conflicts with another request. Please start a new order.";
const rateLimitError =
  "This table is receiving too many orders right now. Please try again shortly.";
const replayRateLimitError =
  "This retry limit has been reached. Please wait a moment before retrying.";
const invalidQrError = "The restaurant or table is not available";

const knownRpcMessages = new Set([
  "A restaurant slug and table token are required",
  "The restaurant or table is not available",
  "The menu or table is not available",
  "At least one item is required",
  "An order cannot contain more than 50 items",
  "Each item needs a menu_item_id and quantity",
  "A valid menu item is required",
  "Quantity must be an integer between 1 and 99",
  "Each menu item may appear only once",
  "A menu item is not available",
  "Special instructions cannot exceed 500 characters",
]);

function errorResponse(
  error: string,
  status: number,
  details?: unknown,
) {
  return NextResponse.json(
    {
      error,
      message: error,
      ...(details ? { details } : {}),
    },
    { status },
  );
}

function rpcErrorMessage(error: unknown) {
  if (
    !error ||
    typeof error !== "object" ||
    !("message" in error)
  ) {
    return "Order could not be created. Please try again.";
  }

  const message = (error as { message?: unknown }).message;

  return typeof message === "string" &&
    knownRpcMessages.has(message)
    ? message
    : "Order could not be created. Please try again.";
}

function toSafeAmount(value: number | string) {
  const amount = typeof value === "number" ? value : Number(value);

  if (
    !Number.isFinite(amount) ||
    amount < 0 ||
    Math.round(amount * 100) > Number.MAX_SAFE_INTEGER
  ) {
    throw new Error("RPC returned an invalid monetary value");
  }

  return Math.round((amount + Number.EPSILON) * 100) / 100;
}

function toOrderNumber(value: number | string) {
  const orderNumber =
    typeof value === "number" ? value : Number(value);

  if (!Number.isSafeInteger(orderNumber) || orderNumber < 1) {
    throw new Error("RPC returned an invalid order number");
  }

  return orderNumber;
}

function getReplayFlag(row: OrderRpcRow) {
  if (typeof row.is_replay === "boolean") {
    return row.is_replay;
  }

  if (typeof row.replayed === "boolean") {
    return row.replayed;
  }

  return null;
}

export async function POST(request: Request) {
  const idempotencyKey = request.headers.get("Idempotency-Key");
  const parsedIdempotencyKey = parseIdempotencyKey(idempotencyKey);

  if (!parsedIdempotencyKey.success) {
    return errorResponse(idempotencyKeyError, 400);
  }

  let body: unknown;

  try {
    body = await request.json();
  } catch {
    return errorResponse("Request body must be valid JSON", 400);
  }

  const parsed = parseCreateOrderInput(body);

  if (!parsed.success) {
    return errorResponse(
      "Invalid order request",
      400,
      formatValidationIssues(parsed.error),
    );
  }

  const input = normalizeCreateOrderInput(parsed.data);

  try {
    const supabase = await createSupabaseServerClient();

    const { data, error } = await supabase.rpc("create_order", {
      p_restaurant_slug: input.restaurant_slug,
      p_table_token: input.table_token,
      p_idempotency_key: parsedIdempotencyKey.data,
      p_items: input.items.map((item) => ({
        menu_item_id: item.menu_item_id,
        quantity: item.quantity,
        ...(item.special_instructions
          ? { special_instructions: item.special_instructions }
          : {}),
      })),
      p_special_instructions: input.special_instructions ?? null,
    });

    if (error) {
      if (error.code === "PZ001") {
        return errorResponse(idempotencyConflictError, 409);
      }

      const isClientError = error.code === "P0001";

      const message = isClientError
        ? rpcErrorMessage(error)
        : "Order could not be created. Please try again.";

      return errorResponse(message, isClientError ? 400 : 500);
    }

    const row = (
      Array.isArray(data) ? data[0] : data
    ) as OrderRpcRow | null;

    if (row?.rejection_code === "INVALID_QR") {
      return errorResponse(invalidQrError, 400);
    }

    if (row?.rejection_code === "INVALID_QR_RATE_LIMITED") {
      return errorResponse(
        "Too many invalid QR attempts. Please use a valid table QR code.",
        429,
      );
    }

    if (row?.rate_limited) {
      return errorResponse(
        row.rejection_code === "REPLAY_RATE_LIMITED"
          ? replayRateLimitError
          : rateLimitError,
        429,
      );
    }

    const isReplay = row ? getReplayFlag(row) : null;

    if (!row?.order_id || !row.status || !row.created_at || isReplay === null) {
      return errorResponse(
        "Order could not be created. Please try again.",
        500,
      );
    }

    const orderNumber = toOrderNumber(row.order_number);
    const totalAmount = toSafeAmount(row.total_amount);

    const order = {
      id: row.order_id,
      order_number: orderNumber,
      status: row.status,
      total_amount: totalAmount,
      created_at: row.created_at,

      // Compatibility aliases for the existing confirmation component.
      orderNumber: String(orderNumber),
      totalAmount,
      createdAt: row.created_at,
    };

    return NextResponse.json(
      {
        order_id: row.order_id,
        order_number: orderNumber,
        status: row.status,
        total_amount: totalAmount,
        created_at: row.created_at,
        replayed: isReplay,
        order,

        // Compatibility with the existing browser data helper.
        orderId: row.order_id,
      },
      { status: isReplay ? 200 : 201 },
    );
  } catch (error) {
    if (error instanceof SupabaseConfigurationError) {
      return errorResponse(
        "Supabase is not configured on the server",
        500,
      );
    }

    return errorResponse(
      "Order could not be created. Please try again.",
      500,
    );
  }
}
