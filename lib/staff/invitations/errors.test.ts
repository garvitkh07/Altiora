import { describe, expect, it } from "vitest";

import { mapStaffInvitationError } from "./errors";

describe("staff invitation errors", () => {
  it("maps authorization and conflict codes", () => {
    expect(mapStaffInvitationError({ code: "42501" }).status).toBe(403);
    expect(mapStaffInvitationError({ code: "23505" }).status).toBe(409);
  });

  it("maps rate limits and expiry safely", () => {
    expect(
      mapStaffInvitationError({
        code: "P0001",
        message: "Acceptance rate limit exceeded",
      }).status,
    ).toBe(429);

    expect(
      mapStaffInvitationError({
        code: "P0001",
        message: "Staff invitation has expired",
      }).status,
    ).toBe(410);
  });

  it("never returns the raw database message", () => {
    const mapped = mapStaffInvitationError({
      code: "P0001",
      message: "secret database detail",
    });

    expect(mapped.message).not.toContain("secret database detail");
  });
});