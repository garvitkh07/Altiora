import { NextResponse } from "next/server";

import { getVerifiedActor } from "@/lib/staff/invitations/actor";
import {
  acceptStaffInvitationSchema,
  formatStaffInvitationValidationIssues,
} from "@/lib/staff/invitations/validation";
import { mapStaffInvitationError } from "@/lib/staff/invitations/errors";
import { hashStaffInvitationToken } from "@/lib/staff/invitations/tokens";
import {
  acceptStaffInvitation as acceptStaffInvitationRpc,
  recordStaffInvitationAcceptAttempt as recordStaffInvitationAcceptAttemptRpc,
  resolveStaffInvitationAcceptAttempt as resolveStaffInvitationAcceptAttemptRpc,
} from "@/lib/staff/invitations/service";
import { validateMutationRequest } from "@/lib/http/same-origin";

export const runtime = "nodejs";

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

  const parsed = acceptStaffInvitationSchema.safeParse(body);
  if (!parsed.success) {
    return errorResponse(
      "Invalid invitation request",
      400,
      formatStaffInvitationValidationIssues(parsed.error),
    );
  }

  const tokenHash = hashStaffInvitationToken(parsed.data.token);

  // Generic errors prevent invitation state enumeration.
  const genericInvalidMessage = "This invitation is no longer available";

  let attemptId: number | null = null;

  try {
    attemptId = await recordStaffInvitationAcceptAttemptRpc({
      actorUserId: actorResult.actor.userId,
      tokenHash,
    });
  } catch (error) {
    const mapped = mapStaffInvitationError(error);
    // A rate-limit rejection should not reveal invitation details.
    return errorResponse(
      mapped.status === 429 ? mapped.message : genericInvalidMessage,
      mapped.status === 429 ? 429 : 400,
    );
  }

  try {
    const accepted = await acceptStaffInvitationRpc({
      actorUserId: actorResult.actor.userId,
      tokenHash,
    });

    try {
      await resolveStaffInvitationAcceptAttemptRpc({
        attemptId: attemptId as number,
        outcome: "SUCCEEDED",
      });
    } catch {
      // The acceptance already committed; retain the attempt as attempted.
    }

    return NextResponse.json(
      {
        membershipId: accepted.membershipId,
        restaurantId: accepted.restaurantId,
        role: accepted.role,
      },
      { status: 200 },
    );
  } catch (error) {
    const mapped = mapStaffInvitationError(error);

    try {
      await resolveStaffInvitationAcceptAttemptRpc({
        attemptId: attemptId as number,
        outcome: "REJECTED",
      });
    } catch {
      // If resolution fails, retain ATTEMPTED.
    }

    const status =
      mapped.status >= 400 && mapped.status < 500 ? mapped.status : 400;

    return errorResponse(genericInvalidMessage, status);
  }
}