import { describe, expect, it, vi } from "vitest";

import {
  generateStaffInvitationToken,
  hashStaffInvitationToken,
  isValidStaffInvitationToken,
} from "./tokens";

vi.mock("server-only", () => ({}));

describe("staff invitation tokens", () => {
  it("generates 32-byte base64url tokens and matching hashes", () => {
    const first = generateStaffInvitationToken();
    const second = generateStaffInvitationToken();

    expect(first.rawToken).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(first.tokenHash).toMatch(/^[0-9a-f]{64}$/);
    expect(first.tokenHash).toBe(hashStaffInvitationToken(first.rawToken));
    expect(first.rawToken).not.toBe(second.rawToken);
  });

  it("validates token format", () => {
    expect(isValidStaffInvitationToken("a".repeat(43))).toBe(true);
    expect(isValidStaffInvitationToken("short")).toBe(false);
    expect(isValidStaffInvitationToken(123)).toBe(false);
  });
});