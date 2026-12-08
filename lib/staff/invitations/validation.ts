import { z } from "zod";

const INVITATION_TOKEN_FORMAT = /^[A-Za-z0-9_-]{43}$/;

const emailSchema = z
  .string({ error: "Email is required" })
  .trim()
  .toLowerCase()
  .max(254, "Email cannot exceed 254 characters")
  .email("Email must be valid");

export const createStaffInvitationSchema = z
  .object({
    restaurantId: z.string().uuid("restaurantId must be a valid UUID"),
    email: emailSchema,
    role: z.enum(["MANAGER", "STAFF"], {
      error: "Role must be MANAGER or STAFF",
    }),
  })
  .strict();

export const acceptStaffInvitationSchema = z
  .object({
    token: z
      .string({ error: "Token is required" })
      .regex(INVITATION_TOKEN_FORMAT, "Token format is invalid"),
  })
  .strict();

export type CreateStaffInvitationInput = z.infer<
  typeof createStaffInvitationSchema
>;
export type AcceptStaffInvitationInput = z.infer<
  typeof acceptStaffInvitationSchema
>;

export function normalizeStaffInvitationEmail(value: string): string {
  return value.trim().toLowerCase();
}

export function parseCreateStaffInvitationInput(input: unknown) {
  return createStaffInvitationSchema.safeParse(input);
}

export function parseAcceptStaffInvitationInput(input: unknown) {
  return acceptStaffInvitationSchema.safeParse(input);
}

export function formatStaffInvitationValidationIssues(error: z.ZodError) {
  return error.issues.map((issue) => ({
    path: issue.path.length > 0 ? issue.path.join(".") : "body",
    message: issue.message,
  }));
}

// Compatibility aliases.
export const createInvitationSchema = createStaffInvitationSchema;
export const acceptInvitationSchema = acceptStaffInvitationSchema;
export const normalizeEmail = normalizeStaffInvitationEmail;
export const parseCreateInvitationInput = parseCreateStaffInvitationInput;
export const parseAcceptInvitationInput = parseAcceptStaffInvitationInput;
export const formatValidationIssues = formatStaffInvitationValidationIssues;