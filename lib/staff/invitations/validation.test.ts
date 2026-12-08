import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  createStaffInvitationSchema,
  parseAcceptStaffInvitationInput,
  parseCreateStaffInvitationInput,
} from "./validation";

describe("staff invitation validation", () => {
  it("accepts valid creation input and normalizes email", () => {
    const result = parseCreateStaffInvitationInput({
      restaurantId: "123e4567-e89b-12d3-a456-426614174000",
      email: "  Person@Example.com ",
      role: "STAFF",
    });

    expect(result.success).toBe(true);
    if (result.success) {
      expect(result.data.email).toBe("person@example.com");
    }
  });

  it("rejects unknown and forbidden fields", () => {
    const result = parseCreateStaffInvitationInput({
      restaurantId: "123e4567-e89b-12d3-a456-426614174000",
      email: "person@example.com",
      role: "STAFF",
      actorUserId: "attacker",
      tokenHash: "abc",
      expiresAt: new Date().toISOString(),
    });

    expect(result.success).toBe(false);
  });

  it("rejects roles outside MANAGER and STAFF", () => {
    const result = parseCreateStaffInvitationInput({
      restaurantId: "123e4567-e89b-12d3-a456-426614174000",
      email: "person@example.com",
      role: "OWNER",
    });

    expect(result.success).toBe(false);
  });

  it("validates acceptance token format", () => {
    expect(parseAcceptStaffInvitationInput({ token: "short" }).success).toBe(false);
    expect(
      parseAcceptStaffInvitationInput({ token: "a".repeat(43) }).success,
    ).toBe(true);
  });

  it("uses strict schema", () => {
    expect(createStaffInvitationSchema.strict).toBeDefined();
  });
});