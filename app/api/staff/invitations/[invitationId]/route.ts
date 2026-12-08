import { NextResponse } from "next/server";
import { z } from "zod";

import { getVerifiedActor } from "@/lib/staff/invitations/actor";
import { mapStaffInvitationError } from "@/lib/staff/invitations/errors";
import { revokeStaffInvitation as revokeStaffInvitationRpc } from "@/lib/staff/invitations/service";
import { validateMutationRequest } from "@/lib/http/same-origin";

export const runtime = "nodejs";

type RouteContext = {
  params: Promise<{
    invitationId: string;
  }>;
};

function errorResponse(error: string, status: number) {
  return NextResponse.json({ error, message: error }, { status });
}

export async function DELETE(request: Request, { params }: RouteContext) {
  const validation = validateMutationRequest(request);
  if (!validation.ok) {
    return errorResponse(validation.error ?? "Invalid request", validation.status);
  }

  const { invitationId } = await params;

  if (!z.string().uuid().safeParse(invitationId).success) {
    return errorResponse("A valid invitation ID is required", 400);
  }

  const actorResult = await getVerifiedActor();
  if (!actorResult.ok) {
    return errorResponse(actorResult.error, actorResult.status);
  }

  try {
    const revoked = await revokeStaffInvitationRpc({
      actorUserId: actorResult.actor.userId,
      invitationId,
    });

    return NextResponse.json({
      invitationId: revoked.invitationId,
      status: revoked.status,
      revokedAt: revoked.revokedAt,
    });
  } catch (error) {
    const mapped = mapStaffInvitationError(error);

    if (mapped.status === 403) {
      return errorResponse(mapped.message, 403);
    }

    return errorResponse("Staff invitation was not found", 404);
  }
}