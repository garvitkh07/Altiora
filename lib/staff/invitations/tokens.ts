import "server-only";

import crypto from "node:crypto";

const RAW_TOKEN_BYTES = 32;
const TOKEN_HASH_ALGORITHM = "sha256";
const TOKEN_FORMAT = /^[A-Za-z0-9_-]{43}$/;

export interface StaffInvitationToken {
  rawToken: string;
  tokenHash: string;
}

export function generateStaffInvitationToken(): StaffInvitationToken {
  const rawToken = crypto.randomBytes(RAW_TOKEN_BYTES).toString("base64url");
  const tokenHash = hashStaffInvitationToken(rawToken);

  return { rawToken, tokenHash };
}

export function hashStaffInvitationToken(rawToken: string): string {
  return crypto
    .createHash(TOKEN_HASH_ALGORITHM)
    .update(rawToken, "utf8")
    .digest("hex");
}

export function isValidStaffInvitationToken(rawToken: unknown): rawToken is string {
  return typeof rawToken === "string" && TOKEN_FORMAT.test(rawToken);
}

export function validateStaffInvitationToken(rawToken: unknown): string {
  if (!isValidStaffInvitationToken(rawToken)) {
    throw new Error("Invalid invitation token");
  }

  return rawToken;
}

// Compatibility aliases.
export const generateToken = generateStaffInvitationToken;
export const createToken = generateStaffInvitationToken;
export const generateInvitationToken = generateStaffInvitationToken;
export const createStaffInvitationToken = generateStaffInvitationToken;
export const hashToken = hashStaffInvitationToken;
export const hashInvitationToken = hashStaffInvitationToken;
export const isValidToken = isValidStaffInvitationToken;
export const isValidInvitationToken = isValidStaffInvitationToken;
export const validateInvitationToken = validateStaffInvitationToken;
export const validateTokenFormat = isValidStaffInvitationToken;