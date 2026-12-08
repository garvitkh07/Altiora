import { describe, expect, it } from "vitest";

import { hasJsonContentType, isSameOriginRequest } from "./same-origin";

describe("same-origin validation", () => {
  it("accepts matching origin", () => {
    const request = new Request("http://example.com/api", {
      headers: {
        origin: "http://example.com",
        host: "example.com",
      },
    });

    expect(isSameOriginRequest(request)).toBe(true);
  });

  it("rejects cross-origin requests", () => {
    const request = new Request("http://example.com/api", {
      headers: {
        origin: "http://evil.example",
        host: "example.com",
      },
    });

    expect(isSameOriginRequest(request)).toBe(false);
  });

  it("validates JSON content type", () => {
    const request = new Request("http://example.com/api", {
      headers: { "content-type": "application/json; charset=utf-8" },
    });

    expect(hasJsonContentType(request)).toBe(true);
  });
});