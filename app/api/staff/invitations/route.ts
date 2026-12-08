import { NextResponse } from "next/server";
import { z } from "zod";

import { getVerifiedActor } from "@/lib/staff/invitations/actor";
import {
  createStaffInvitationSchema,
  formatStaffInvitationValidationIssues,
} from "@/lib/staff/invitations/validation";
import { mapStaffInvitationError } from "@/lib/staff/invitations/errors";
import {
  generateStaffInvitationToken,
} from "@/lib/staff/invitations/tokens";
import {
  createStaffInvitation as createStaffInvitationRpc,
  listStaffInvitations as listStaffInvitationsRpc,
  compensateStaffInvitationEmailFailure as compensateStaffInvitationEmailFailureRpc,
} from "@/lib/staff/invitations/service";
import { getStaffInvitationEmailAdapter } from "@/lib/staff/invitations/email";
import { validateMutationRequest } from "@/lib/http/same-origin";

export const runtime = "nodejs";

const uuidSchema = z.string().uuid();

function errorResponse(error: string, status: number, details?: unknown) {
  return NextResponse.json(
    {
      error,
      message: error,
      ...(details ? { details } : {}),
    },
    { status },
  );
}

export async function POST(request: Request) {
  const validation = validateMutationRequest(request);
  if (!validation.ok) {
    return errorResponse(validation.error ?? "Invalid request", validation.status);
  }

  const actorResult = await getVerifiedActor();
  if (!actorResult.ok) {
    return errorResponse(actorResult.error, actorResult.status);
  }

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return errorResponse("Request body must be valid JSON", 400);
  }

  const parsed = createStaffInvitationSchema.safeParse(body);
  if (!parsed.success) {
    return errorResponse(
      "Invalid invitation request",
      400,
      formatStaffInvitationValidationIssues(parsed.error),
    );
  }

  const { rawToken, tokenHash } = generateStaffInvitationToken();
  const expiresAt = new Date(
    Date.now() + 48 * 60 * 60 * 1000,
  ).toISOString();

  let invitationId: string;
  let invitationExpiresAt: string;

  try {
    const created = await createStaffInvitationRpc({
      actorUserId: actorResult.actor.userId,
      restaurantId: parsed.data.restaurantId,
      emailNormalized: parsed.data.email,
      role: parsed.data.role,
      tokenHash,
      expiresAt,
    });

    invitationId = created.invitationId;
    invitationExpiresAt = created.expiresAt;
  } catch (error) {
    const mapped = mapStaffInvitationError(error);
    return errorResponse(mapped.message, mapped.status);
  }

  const invitationUrl = new URL(
    "/staff/invitations/accept",
    request.url,
  );
  invitationUrl.searchParams.set("token", rawToken);

  try {
    await getStaffInvitationEmailAdapter().sendInvitation({
      to: parsed.data.email,
      role: parsed.data.role,
      invitationUrl: invitationUrl.toString(),
      expiresAt: invitationExpiresAt,
    });
  } catch {
    try {
      await compensateStaffInvitationEmailFailureRpc({
        actorUserId: actorResult.actor.userId,
        invitationId,
      });
    } catch {
      // Compensation failure is intentionally not exposed.
    }

    return errorResponse("Invitation email could not be sent", 502);
  }

  return NextResponse.json(
    {
      invitationId,
      expiresAt: invitationExpiresAt,
    },
    { status: 201 },
  );
}

export async function GET(request: Request) {
  const actorResult = await getVerifiedActor();
  if (!actorResult.ok) {
    return errorResponse(actorResult.error, actorResult.status);
  }

  const restaurantId = new URL(request.url).searchParams.get("restaurantId");

  const parsedRestaurantId = uuidSchema.safeParse(restaurantId);
  if (!parsedRestaurantId.success) {
    return errorResponse("A valid restaurant ID is required", 400);
  }

  try {
    const invitations = await listStaffInvitationsRpc({
      actorUserId: actorResult.actor.userId,
      restaurantId: parsedRestaurantId.data,
    });

    return NextResponse.json({ invitations });
  } catch (error) {
    const mapped = mapStaffInvitationError(error);
    return errorResponse(mapped.message, mapped.status);
  }
}