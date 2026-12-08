import "server-only";

import nodemailer from "nodemailer";

export interface StaffInvitationEmailMessage {
  to: string;
  role: "MANAGER" | "STAFF";
  invitationUrl: string;
  expiresAt: string;
}

export interface StaffInvitationEmailAdapter {
  sendInvitation(message: StaffInvitationEmailMessage): Promise<void>;
}

interface SmtpConfig {
  host: string;
  port: number;
  secure: boolean;
  requireTls: boolean;
  user?: string;
  pass?: string;
  from: string;
  rejectUnauthorized: boolean;
  connectionTimeout: number;
  greetingTimeout: number;
  socketTimeout: number;
}

const CONNECTION_TIMEOUT_MS = 10_000;
const GREETING_TIMEOUT_MS = 10_000;
const SOCKET_TIMEOUT_MS = 10_000;

function readEnv(name: string): string | undefined {
  const value = process.env[name];
  return value?.trim() ? value.trim() : undefined;
}

function rejectControlCharacters(value: string, fieldName: string): void {
  if (/[\r\n\0\x00-\x1f\x7f]/.test(value)) {
    throw new Error(`Invalid ${fieldName}: control characters are not allowed`);
  }
}

function validateMailbox(value: string, fieldName: string): string {
  const normalized = value.trim();
  rejectControlCharacters(normalized, fieldName);

  if (!normalized) {
    throw new Error(`${fieldName} is required`);
  }

  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(normalized)) {
    throw new Error(`Invalid ${fieldName}`);
  }

  return normalized;
}

function validateText(value: unknown, fieldName: string): string {
  if (typeof value !== "string") {
    throw new Error(`${fieldName} is required`);
  }

  const normalized = value.trim();

  if (!normalized) {
    throw new Error(`${fieldName} is required`);
  }

  rejectControlCharacters(normalized, fieldName);

  return normalized;
}

function getSmtpConfig(): SmtpConfig {
  const host = validateText(readEnv("SMTP_HOST") ?? "", "SMTP_HOST");
  if (!host) {
    throw new Error("SMTP is not configured");
  }

  rejectControlCharacters(host, "SMTP_HOST");

  const secure = readEnv("SMTP_SECURE") === "true";
  const defaultPort = secure ? 465 : 587;
  const rawPort = readEnv("SMTP_PORT");
  const port = rawPort ? Number(rawPort) : defaultPort;

  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error("Invalid SMTP_PORT");
  }

  const user = readEnv("SMTP_USER");
  const pass = readEnv("SMTP_PASS");

  if ((user && !pass) || (!user && pass)) {
    throw new Error("SMTP_USER and SMTP_PASS must both be configured");
  }

  if (user) {
    rejectControlCharacters(user, "SMTP_USER");
  }

  if (pass) {
    rejectControlCharacters(pass, "SMTP_PASS");
  }

  const from = validateMailbox(
    readEnv("SMTP_FROM") ?? "invitations@altiora.local",
    "SMTP_FROM",
  );

  const allowInsecureOverride = process.env.NODE_ENV === "development";
  let rejectUnauthorized = true;

  if (readEnv("SMTP_REJECT_UNAUTHORIZED") === "false") {
    if (!allowInsecureOverride) {
      throw new Error(
        "TLS certificate verification cannot be disabled in production",
      );
    }

    rejectUnauthorized = false;
  }

  // Credentials are never permitted over plaintext. When credentials are
  // configured on a non-implicit-TLS connection, STARTTLS is mandatory.
  const requireTls = Boolean(user || pass) && !secure;

  return {
    host,
    port,
    secure,
    requireTls,
    user,
    pass,
    from,
    rejectUnauthorized,
    connectionTimeout: CONNECTION_TIMEOUT_MS,
    greetingTimeout: GREETING_TIMEOUT_MS,
    socketTimeout: SOCKET_TIMEOUT_MS,
  };
}

function validateMessage(message: StaffInvitationEmailMessage): {
  to: string;
  role: "MANAGER" | "STAFF";
  invitationUrl: string;
  expiresAt: string;
} {
  const to = validateMailbox(message.to, "recipient");

  if (message.role !== "MANAGER" && message.role !== "STAFF") {
    throw new Error("Invalid invitation role");
  }

  if (typeof message.invitationUrl !== "string") {
    throw new Error("Invalid invitation URL");
  }

  rejectControlCharacters(message.invitationUrl, "invitation URL");

  let parsedUrl: URL;

  try {
    parsedUrl = new URL(message.invitationUrl);
  } catch {
    throw new Error("Invalid invitation URL");
  }

  if (parsedUrl.protocol !== "http:" && parsedUrl.protocol !== "https:") {
    throw new Error("Invalid invitation URL");
  }

  const expiresAt = validateText(message.expiresAt, "expiresAt");

  if (Number.isNaN(Date.parse(expiresAt))) {
    throw new Error("Invalid invitation expiry");
  }

  return {
    to,
    role: message.role,
    invitationUrl: message.invitationUrl,
    expiresAt,
  };
}

export class SmtpStaffInvitationEmailAdapter
  implements StaffInvitationEmailAdapter
{
  async sendInvitation(message: StaffInvitationEmailMessage): Promise<void> {
    const config = getSmtpConfig();
    const validatedMessage = validateMessage(message);

    const transporter = nodemailer.createTransport({
      host: config.host,
      port: config.port,
      secure: config.secure,
      requireTLS: config.requireTls,
      disableFileAccess: true,
      disableUrlAccess: true,
      auth:
        config.user && config.pass
          ? {
              user: config.user,
              pass: config.pass,
            }
          : undefined,
      tls: {
        rejectUnauthorized: config.rejectUnauthorized,
        minVersion: "TLSv1.2",
      },
      connectionTimeout: config.connectionTimeout,
      greetingTimeout: config.greetingTimeout,
      socketTimeout: config.socketTimeout,
    });

    try {
      await transporter.sendMail({
        from: config.from,
        to: validatedMessage.to,
        subject: "Staff invitation",
        disableFileAccess: true,
        disableUrlAccess: true,
        text: [
          `You have been invited as ${validatedMessage.role}.`,
          "",
          `Accept your invitation: ${validatedMessage.invitationUrl}`,
          "",
          `This invitation expires at ${validatedMessage.expiresAt}.`,
          "",
        ].join("\n"),
      });
    } finally {
      transporter.close();
    }
  }
}

// Backwards-compatible aliases for callers/tests that expect the previous
// console adapter name. The implementation is now fail-closed SMTP delivery.
export class ConsoleStaffInvitationEmailAdapter extends SmtpStaffInvitationEmailAdapter {}
export class MailpitStaffInvitationEmailAdapter extends SmtpStaffInvitationEmailAdapter {}
export class DevelopmentSmtpStaffInvitationEmailAdapter extends SmtpStaffInvitationEmailAdapter {}

export function getStaffInvitationEmailAdapter(): StaffInvitationEmailAdapter {
  return new SmtpStaffInvitationEmailAdapter();
}

export function createStaffInvitationEmailAdapter(): StaffInvitationEmailAdapter {
  return getStaffInvitationEmailAdapter();
}
