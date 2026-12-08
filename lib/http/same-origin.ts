export interface RequestValidationResult {
  ok: boolean;
  status: number;
  error?: string;
}

export function isSameOriginRequest(request: Request): boolean {
  const origin = request.headers.get("origin");

  if (origin) {
    try {
      const parsedOrigin = new URL(origin);
      const host = request.headers.get("host");

      return Boolean(host) && parsedOrigin.host === host;
    } catch {
      return false;
    }
  }

  const referer = request.headers.get("referer");

  if (referer) {
    try {
      const parsedReferer = new URL(referer);
      const host = request.headers.get("host");

      return Boolean(host) && parsedReferer.host === host;
    } catch {
      return false;
    }
  }

  // Cookie-authenticated browser mutations are expected to carry an Origin.
  return false;
}

export function hasJsonContentType(request: Request): boolean {
  const contentType = request.headers.get("content-type");

  if (!contentType) {
    return false;
  }

  const normalized = contentType.split(";")[0]?.trim().toLowerCase();
  return normalized === "application/json";
}

export function validateMutationRequest(
  request: Request,
): RequestValidationResult {
  if (!isSameOriginRequest(request)) {
    return {
      ok: false,
      status: 403,
      error: "Cross-origin request rejected",
    };
  }

  if (!hasJsonContentType(request)) {
    return {
      ok: false,
      status: 415,
      error: "Content-Type must be application/json",
    };
  }

  return { ok: true, status: 200 };
}

// Compatibility aliases.
export const isSameOrigin = isSameOriginRequest;
export const requireSameOrigin = isSameOriginRequest;
export const validateSameOrigin = isSameOriginRequest;