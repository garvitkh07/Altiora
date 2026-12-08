import "server-only";

import { createClient } from "@supabase/supabase-js";
import type { SupabaseClient } from "@supabase/supabase-js";

import { SupabaseConfigurationError } from "./env";

export interface SupabaseStaffAdminEnv {
  url: string;
  secretKey: string;
}

function requiredServerValue(
  value: string | undefined,
  name: string,
): string {
  const normalizedValue = value?.trim();

  if (!normalizedValue) {
    throw new SupabaseConfigurationError(name);
  }

  return normalizedValue;
}

function validateSupabaseUrl(value: string, variableName: string): void {
  try {
    const parsed = new URL(value);

    if (
      (parsed.protocol !== "https:" && parsed.protocol !== "http:") ||
      !parsed.hostname
    ) {
      throw new Error("Unsupported Supabase URL");
    }
  } catch {
    throw new SupabaseConfigurationError(variableName);
  }
}

/**
 * Reads only server-side Supabase configuration. The URL may come from the
 * public configuration, but the credential must be a dedicated secret value.
 */
export function getSupabaseStaffAdminEnv(): SupabaseStaffAdminEnv {
  const url =
    process.env.SUPABASE_URL?.trim() ||
    process.env.NEXT_PUBLIC_SUPABASE_URL?.trim();

  const secretKey =
    process.env.SUPABASE_SECRET_KEY?.trim() ||
    process.env.SUPABASE_SERVICE_ROLE_KEY?.trim();

  const urlValue = requiredServerValue(url, "SUPABASE_URL");
  const keyName =
    process.env.SUPABASE_SECRET_KEY?.trim()
      ? "SUPABASE_SECRET_KEY"
      : "SUPABASE_SERVICE_ROLE_KEY";
  const keyValue = requiredServerValue(secretKey, keyName);

  validateSupabaseUrl(urlValue, "SUPABASE_URL");

  return {
    url: urlValue,
    secretKey: keyValue,
  };
}

/**
 * Creates a server-only Supabase client for protected invitation RPCs.
 * It never uses browser cookies or a user's Authorization header.
 */
export function createSupabaseAdminClient(): SupabaseClient {
  return createSupabaseStaffAdminClient();
}

export function getSupabaseStaffAdminClient(): SupabaseClient {
  return createSupabaseStaffAdminClient();
}

export function createSupabaseStaffAdminClient(): SupabaseClient {
  const { url, secretKey } = getSupabaseStaffAdminEnv();

  return createClient(url, secretKey, {
    auth: {
      persistSession: false,
      autoRefreshToken: false,
    },
  });
}