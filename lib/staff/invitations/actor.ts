import "server-only";

import type { User } from "@supabase/supabase-js";

import { SupabaseConfigurationError } from "@/lib/supabase/env";
import { createSupabaseServerClient } from "@/lib/supabase/server";

export interface VerifiedActor {
  userId: string;
  email: string | null;
  user: User;
}

export type ActorResult =
  | { ok: true; actor: VerifiedActor }
  | { ok: false; status: number; error: string };

function authFailure(status: number, error: string): ActorResult {
  return { ok: false, status, error };
}

/**
 * Verifies the caller exclusively through the Supabase SSR server client.
 * The resulting user id is the only actor identity trusted by invitation APIs.
 */
export async function getVerifiedActor(): Promise<ActorResult> {
  let supabase: Awaited<ReturnType<typeof createSupabaseServerClient>>;

  try {
    supabase = await createSupabaseServerClient();
  } catch (error) {
    if (error instanceof SupabaseConfigurationError) {
      return authFailure(500, "Supabase is not configured on the server");
    }

    return authFailure(500, "Your session could not be verified");
  }

  try {
    const {
      data: { user },
      error: userError,
    } = await supabase.auth.getUser();

    if (userError || !user) {
      return authFailure(401, "Authentication is required");
    }

    return {
      ok: true,
      actor: {
        userId: user.id,
        email: user.email ?? null,
        user,
      },
    };
  } catch (error) {
    if (error instanceof SupabaseConfigurationError) {
      return authFailure(500, "Supabase is not configured on the server");
    }

    return authFailure(500, "Your session could not be verified");
  }
}

// Convenience accessors for callers/tests that expect an actor id directly.
export async function getVerifiedActorId(): Promise<string> {
  const result = await getVerifiedActor();

  if (!result.ok) {
    throw new Error(result.error);
  }

  return result.actor.userId;
}

// Compatibility aliases for callers/tests that use alternate names.
export const getActor = getVerifiedActor;
export const verifyActor = getVerifiedActor;
export const getAuthenticatedActor = getVerifiedActor;
export const getActorId = getVerifiedActor;
export const authenticateActor = getVerifiedActor;