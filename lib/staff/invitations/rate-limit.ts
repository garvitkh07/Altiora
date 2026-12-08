import type { SupabaseClient } from "@supabase/supabase-js";

export type AcceptanceAttemptOutcome = "SUCCEEDED" | "REJECTED" | "ERROR";

export async function recordStaffInvitationAcceptAttempt(
  client: SupabaseClient,
  actorUserId: string,
  tokenHash: string,
): Promise<number> {
  const { data, error } = await client.rpc(
    "record_staff_invitation_accept_attempt",
    {
      p_actor_user_id: actorUserId,
      p_token_hash: tokenHash,
    },
  );

  if (error) {
    throw error;
  }

  if (typeof data !== "number" || !Number.isSafeInteger(data)) {
    throw new Error("Invalid acceptance attempt id");
  }

  return data;
}

export async function resolveStaffInvitationAcceptAttempt(
  client: SupabaseClient,
  attemptId: number,
  outcome: AcceptanceAttemptOutcome,
): Promise<void> {
  const { error } = await client.rpc(
    "resolve_staff_invitation_accept_attempt",
    {
      p_attempt_id: attemptId,
      p_outcome: outcome,
    },
  );

  if (error) {
    throw error;
  }
}

export function isStaffInvitationRateLimitError(error: unknown): boolean {
  if (!error || typeof error !== "object" || !("message" in error)) {
    return false;
  }

  const message = (error as { message?: unknown }).message;
  return (
    typeof message === "string" &&
    message.toLowerCase().includes("rate limit")
  );
}

// Compatibility aliases.
export const recordAcceptanceAttempt = recordStaffInvitationAcceptAttempt;
export const resolveAcceptanceAttempt = resolveStaffInvitationAcceptAttempt;
export const isRateLimitError = isStaffInvitationRateLimitError;