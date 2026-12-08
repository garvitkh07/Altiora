import "server-only";

import { createSupabaseStaffAdminClient } from "@/lib/supabase/staff-admin";
import {
  recordStaffInvitationAcceptAttempt as recordAcceptanceAttemptRpc,
  resolveStaffInvitationAcceptAttempt as resolveAcceptanceAttemptRpc,
} from "./rate-limit";

export interface CreatedStaffInvitation {
  invitationId: string;
  restaurantId: string;
  emailNormalized: string;
  role: "MANAGER" | "STAFF";
  expiresAt: string;
}

export interface AcceptedStaffInvitation {
  membershipId: string;
  restaurantId: string;
  role: "MANAGER" | "STAFF";
}

export interface RevokedStaffInvitation {
  invitationId: string;
  status: string;
  revokedAt: string;
}

export interface ListedStaffInvitation {
  invitationId: string;
  emailNormalized: string;
  role: "MANAGER" | "STAFF";
  status: string;
  createdAt: string;
  expiresAt: string;
  revokedAt: string | null;
}

function asString(value: unknown): string {
  if (typeof value !== "string") {
    throw new Error("Invalid RPC response");
  }

  return value;
}

function asNullableString(value: unknown): string | null {
  if (value === null || value === undefined) {
    return null;
  }

  return asString(value);
}

function rowOf(data: unknown): Record<string, unknown> {
  if (Array.isArray(data)) {
    const first = data[0];
    if (!first || typeof first !== "object") {
      throw new Error("Invalid RPC response");
    }
    return first as Record<string, unknown>;
  }

  if (!data || typeof data !== "object") {
    throw new Error("Invalid RPC response");
  }

  return data as Record<string, unknown>;
}

export async function createStaffInvitationRpc(input: {
  actorUserId: string;
  restaurantId: string;
  emailNormalized: string;
  role: "MANAGER" | "STAFF";
  tokenHash: string;
  expiresAt: string;
}): Promise<CreatedStaffInvitation> {
  const client = createSupabaseStaffAdminClient();
  const { data, error } = await client.rpc("create_staff_invitation", {
    p_actor_user_id: input.actorUserId,
    p_restaurant_id: input.restaurantId,
    p_email_normalized: input.emailNormalized,
    p_role: input.role,
    p_token_hash: input.tokenHash,
    p_expires_at: input.expiresAt,
  });

  if (error) {
    throw error;
  }

  const row = rowOf(data);

  return {
    invitationId: asString(row.invitation_id),
    restaurantId: asString(row.restaurant_id),
    emailNormalized: asString(row.email_normalized),
    role: asString(row.role) as "MANAGER" | "STAFF",
    expiresAt: asString(row.expires_at),
  };
}

export async function acceptStaffInvitationRpc(input: {
  actorUserId: string;
  tokenHash: string;
}): Promise<AcceptedStaffInvitation> {
  const client = createSupabaseStaffAdminClient();
  const { data, error } = await client.rpc("accept_staff_invitation", {
    p_actor_user_id: input.actorUserId,
    p_token_hash: input.tokenHash,
  });

  if (error) {
    throw error;
  }

  const row = rowOf(data);

  return {
    membershipId: asString(row.membership_id),
    restaurantId: asString(row.restaurant_id),
    role: asString(row.role) as "MANAGER" | "STAFF",
  };
}

export async function revokeStaffInvitationRpc(input: {
  actorUserId: string;
  invitationId: string;
}): Promise<RevokedStaffInvitation> {
  const client = createSupabaseStaffAdminClient();
  const { data, error } = await client.rpc("revoke_staff_invitation", {
    p_actor_user_id: input.actorUserId,
    p_invitation_id: input.invitationId,
  });

  if (error) {
    throw error;
  }

  const row = rowOf(data);

  return {
    invitationId: asString(row.invitation_id),
    status: asString(row.status),
    revokedAt: asString(row.revoked_at),
  };
}

export async function listStaffInvitationsRpc(input: {
  actorUserId: string;
  restaurantId: string;
}): Promise<ListedStaffInvitation[]> {
  const client = createSupabaseStaffAdminClient();
  const { data, error } = await client.rpc("list_staff_invitations", {
    p_actor_user_id: input.actorUserId,
    p_restaurant_id: input.restaurantId,
  });

  if (error) {
    throw error;
  }

  if (!Array.isArray(data)) {
    return [];
  }

  return data.map((row) => {
    const record = row as Record<string, unknown>;
    return {
      invitationId: asString(record.invitation_id),
      emailNormalized: asString(record.email_normalized),
      role: asString(record.role) as "MANAGER" | "STAFF",
      status: asString(record.status),
      createdAt: asString(record.created_at),
      expiresAt: asString(record.expires_at),
      revokedAt: asNullableString(record.revoked_at),
    };
  });
}

export async function recordStaffInvitationAcceptAttemptRpc(input: {
  client?: ReturnType<typeof createSupabaseStaffAdminClient>;
  actorUserId: string;
  tokenHash: string;
}): Promise<number> {
  const client = input.client ?? createSupabaseStaffAdminClient();
  return recordAcceptanceAttemptRpc(client, input.actorUserId, input.tokenHash);
}

export async function resolveStaffInvitationAcceptAttemptRpc(input: {
  client?: ReturnType<typeof createSupabaseStaffAdminClient>;
  attemptId: number;
  outcome: "SUCCEEDED" | "REJECTED" | "ERROR";
}): Promise<void> {
  const client = input.client ?? createSupabaseStaffAdminClient();
  return resolveAcceptanceAttemptRpc(client, input.attemptId, input.outcome);
}

export async function compensateStaffInvitationEmailFailureRpc(input: {
  actorUserId: string;
  invitationId: string;
}): Promise<void> {
  const client = createSupabaseStaffAdminClient();
  const { error } = await client.rpc(
    "compensate_staff_invitation_email_failure",
    {
      p_actor_user_id: input.actorUserId,
      p_invitation_id: input.invitationId,
    },
  );

  if (error) {
    throw error;
  }
}

// Compatibility aliases expected by routes/service callers.
export const createStaffInvitation = createStaffInvitationRpc;
export const acceptStaffInvitation = acceptStaffInvitationRpc;
export const revokeStaffInvitation = revokeStaffInvitationRpc;
export const listStaffInvitations = listStaffInvitationsRpc;
export const recordStaffInvitationAcceptAttempt =
  recordStaffInvitationAcceptAttemptRpc;
export const resolveStaffInvitationAcceptAttempt =
  resolveStaffInvitationAcceptAttemptRpc;
export const compensateStaffInvitationEmailFailure =
  compensateStaffInvitationEmailFailureRpc;

export const staffInvitationService = {
  create: createStaffInvitationRpc,
  accept: acceptStaffInvitationRpc,
  revoke: revokeStaffInvitationRpc,
  list: listStaffInvitationsRpc,
  recordAcceptanceAttempt: recordStaffInvitationAcceptAttemptRpc,
  resolveAcceptanceAttempt: resolveStaffInvitationAcceptAttemptRpc,
  compensateEmailFailure: compensateStaffInvitationEmailFailureRpc,
};