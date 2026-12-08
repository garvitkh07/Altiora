export interface StaffInvitationHttpError {
  status: number;
  message: string;
  code?: string | null;
}

function errorCode(error: unknown): string | null {
  if (!error || typeof error !== "object" || !("code" in error)) {
    return null;
  }

  const code = (error as { code?: unknown }).code;
  return typeof code === "string" ? code : null;
}

function errorMessage(error: unknown): string {
  if (!error || typeof error !== "object" || !("message" in error)) {
    return "";
  }

  const message = (error as { message?: unknown }).message;
  return typeof message === "string" ? message.toLowerCase() : "";
}

export function mapStaffInvitationError(
  error: unknown,
): StaffInvitationHttpError {
  const code = errorCode(error);
  const message = errorMessage(error);

  if (code === "42501") {
    return {
      status: 403,
      code,
      message: "You are not authorized to perform this action",
    };
  }

  if (code === "23505") {
    return {
      status: 409,
      code,
      message: "This invitation conflicts with an existing invitation",
    };
  }

  if (code === "P0001") {
    if (message.includes("rate limit")) {
      return {
        status: 429,
        code,
        message: "Too many invitation requests. Please try again later.",
      };
    }

    if (message.includes("expired")) {
      return {
        status: 410,
        code,
        message: "This invitation is no longer available",
      };
    }

    if (message.includes("revoked")) {
      return {
        status: 410,
        code,
        message: "This invitation is no longer available",
      };
    }

    if (
      message.includes("already been accepted") ||
      message.includes("already has a membership")
    ) {
      return {
        status: 409,
        code,
        message: "This invitation is no longer available",
      };
    }

    if (message.includes("mismatch") || message.includes("does not match")) {
      return {
        status: 403,
        code,
        message: "This invitation is no longer available",
      };
    }

    return {
      status: 400,
      code,
      message: "Invalid staff invitation request",
    };
  }

  if (code === "PZ900" || code?.startsWith("PZ")) {
    return {
      status: 503,
      code,
      message: "Invitation service is temporarily unavailable",
    };
  }

  return {
    status: 500,
    code,
    message: "The invitation request could not be completed",
  };
}

// Compatibility aliases.
export const mapInvitationError = mapStaffInvitationError;
export const mapSqlStateToHttp = mapStaffInvitationError;
export const toHttpError = mapStaffInvitationError;