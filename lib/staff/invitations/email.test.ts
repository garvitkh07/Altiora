import { execSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import net from "node:net";
import tls from "node:tls";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

let tlsCert: string | null = null;
let tlsKey: string | null = null;
let tlsAvailable = false;

beforeAll(() => {
  try {
    const dir = mkdtempSync(join(tmpdir(), "altiora-smtp-"));
    execSync(
      `openssl req -x509 -newkey rsa:2048 -keyout ${join(dir, "key.pem")} -out ${join(dir, "cert.pem")} -days 3650 -nodes -subj "//CN=localhost"`,
      { stdio: "ignore" },
    );
    tlsCert = readFileSync(join(dir, "cert.pem"), "utf8");
    tlsKey = readFileSync(join(dir, "key.pem"), "utf8");
    tlsAvailable = true;
    rmSync(dir, { recursive: true, force: true });
  } catch {
    tlsAvailable = false;
  }
});

function createServer(handler: (socket: net.Socket) => void): Promise<{
  port: number;
  server: net.Server;
  close: () => Promise<void>;
}> {
  return new Promise((resolve) => {
    const server = net.createServer(handler);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address() as net.AddressInfo;
      resolve({
        port: address.port,
        server,
        close: () =>
          new Promise((res) => {
            server.close(() => res());
          }),
      });
    });
  });
}

function createTlsServer(
  handler: (socket: tls.TLSSocket) => void,
): Promise<{ port: number; server: tls.Server; close: () => Promise<void> }> {
  return new Promise((resolve) => {
    const server = tls.createServer(
      { key: tlsKey!, cert: tlsCert! },
      handler,
    );
    server.listen(0, "127.0.0.1", () => {
      const address = server.address() as net.AddressInfo;
      resolve({
        port: address.port,
        server,
        close: () =>
          new Promise((res) => {
            server.close(() => res());
          }),
      });
    });
  });
}

describe("SMTP security", () => {
  afterEach(() => {
    delete process.env.SMTP_HOST;
    delete process.env.SMTP_PORT;
    delete process.env.SMTP_SECURE;
    delete process.env.SMTP_USER;
    delete process.env.SMTP_PASS;
    delete process.env.SMTP_FROM;
    delete process.env.SMTP_REJECT_UNAUTHORIZED;
    (process.env as Record<string, string>).NODE_ENV = "test";
  });

  it("fails closed when SMTP_HOST is missing", async () => {
    delete process.env.SMTP_HOST;
    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();
  });

  it("cannot disable TLS verification in production", async () => {
    (process.env as Record<string, string>).NODE_ENV = "production";
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_REJECT_UNAUTHORIZED = "false";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/cannot be disabled in production/i);
  });

  it("rejects CRLF injection in recipient", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com\r\nRCPT TO:<attacker@example.com>",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();
  });

  it("rejects invalid recipient addresses", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "not-an-email",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();
  });

  it("rejects CRLF injection in invitation URL", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc\r\nX-Injected: yes",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();
  });

  it("does not send AUTH over plaintext (server without STARTTLS)", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_SECURE = "false";
    process.env.SMTP_USER = "smtp-user";
    process.env.SMTP_PASS = "smtp-pass";
    process.env.SMTP_FROM = "sender@example.com";

    const received: string[] = [];
    const { port, close } = await createServer((socket) => {
      socket.write("220 localhost ESMTP\r\n");
      socket.on("data", (chunk) => {
        const text = chunk.toString("utf8");
        received.push(text);
        if (text.includes("EHLO")) {
          socket.write("250-localhost\r\n250 HELP\r\n");
        }
        if (text.includes("QUIT")) {
          socket.write("221 bye\r\n");
          socket.end();
        }
      });
    });

    process.env.SMTP_PORT = String(port);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();

    const allReceived = received.join("");
    expect(allReceived).not.toMatch(/AUTH LOGIN/i);
    expect(allReceived).not.toContain("smtp-user");
    expect(allReceived).not.toContain("smtp-pass");

    await close();
  }, 15000);

  it("fails on STARTTLS negotiation failure", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_SECURE = "false";
    process.env.SMTP_FROM = "sender@example.com";

    const { port, close } = await createServer((socket) => {
      socket.write("220 localhost ESMTP\r\n");
      socket.on("data", (chunk) => {
        const text = chunk.toString("utf8");
        if (text.includes("EHLO")) {
          socket.write("250-localhost\r\n250-STARTTLS\r\n250 HELP\r\n");
        } else if (text.includes("STARTTLS")) {
          socket.write("220 Ready to start TLS\r\n");
          // Send garbage to break TLS handshake.
          socket.write("NOT-TLS-DATA");
          socket.end();
        }
      });
    });

    process.env.SMTP_PORT = String(port);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();

    await close();
  }, 15000);

  it("times out on unresponsive server", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_SECURE = "false";
    process.env.SMTP_FROM = "sender@example.com";

    const { port, close } = await createServer((socket) => {
      // Accept connection but never respond.
      socket.resume();
    });

    process.env.SMTP_PORT = String(port);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();

    await close();
  }, 15000);

  it("rejects self-signed certificate by default", async () => {
    if (!tlsAvailable) return;

    (process.env as Record<string, string>).NODE_ENV = "test";
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_SECURE = "true";
    process.env.SMTP_FROM = "sender@example.com";
    delete process.env.SMTP_REJECT_UNAUTHORIZED;

    const { port, close } = await createTlsServer((socket) => {
      socket.write("220 localhost ESMTP\r\n");
      socket.on("data", (chunk) => {
        const text = chunk.toString("utf8");
        if (text.includes("EHLO")) {
          socket.write("250-localhost\r\n250 HELP\r\n");
        }
        if (text.includes("QUIT")) {
          socket.write("221 bye\r\n");
          socket.end();
        }
      });
    });

    process.env.SMTP_PORT = String(port);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();

    await close();
  }, 15000);

  it("allows local override in development", async () => {
    if (!tlsAvailable) return;

    (process.env as Record<string, string>).NODE_ENV = "development";
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_SECURE = "true";
    process.env.SMTP_FROM = "sender@example.com";
    process.env.SMTP_REJECT_UNAUTHORIZED = "false";

    const received: string[] = [];
    const { port, close } = await createTlsServer((socket) => {
      socket.write("220 localhost ESMTP\r\n");
      socket.on("data", (chunk) => {
        received.push(chunk.toString("utf8"));
        const text = chunk.toString("utf8");
        if (text.includes("EHLO")) {
          socket.write("250-localhost\r\n250 HELP\r\n");
        }
        if (text.includes("MAIL FROM")) {
          socket.write("250 OK\r\n");
        }
        if (text.includes("RCPT TO")) {
          socket.write("250 OK\r\n");
        }
        if (text.includes("DATA")) {
          socket.write("354 End data\r\n");
        }
        if (text.includes("\r\n.\r\n")) {
          socket.write("250 Accepted\r\n");
        }
        if (text.includes("QUIT")) {
          socket.write("221 bye\r\n");
          socket.end();
        }
      });
    });

    process.env.SMTP_PORT = String(port);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await getStaffInvitationEmailAdapter().sendInvitation({
      to: "recipient@example.com",
      role: "STAFF",
      invitationUrl: "http://localhost/accept?token=abc",
      expiresAt: "2026-11-04T00:00:00.000Z",
    });

    expect(received.join("")).toContain("MAIL FROM");

    await close();
  }, 15000);

  it("rejects invalid SMTP host with control characters", async () => {
    process.env.SMTP_HOST = "bad\r\nhost";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();
  });

  it("rejects invalid SMTP port", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "not-a-number";
    process.env.SMTP_FROM = "sender@example.com";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/SMTP_PORT/i);
  });

  it("rejects invalid sender", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "not-an-email";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow();
  });

  it("rejects mismatched SMTP credentials", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";
    process.env.SMTP_USER = "smtp-user";
    delete process.env.SMTP_PASS;

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/SMTP_USER and SMTP_PASS/i);
  });

  it("rejects production override when NODE_ENV is undefined", async () => {
    delete (process.env as Record<string, string | undefined>).NODE_ENV;
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";
    process.env.SMTP_REJECT_UNAUTHORIZED = "false";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/cannot be disabled/i);
  });

  it("rejects override in production", async () => {
    (process.env as Record<string, string>).NODE_ENV = "production";
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";
    process.env.SMTP_REJECT_UNAUTHORIZED = "false";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/cannot be disabled/i);
  });

  it("permits override in development", async () => {
    (process.env as Record<string, string>).NODE_ENV = "development";
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";
    process.env.SMTP_REJECT_UNAUTHORIZED = "false";

    const nodemailer = await import("nodemailer");
    const closeSpy = vi.fn();
    vi.spyOn(nodemailer.default, "createTransport").mockReturnValue({
      sendMail: vi.fn().mockResolvedValue({}),
      close: closeSpy,
    } as any);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).resolves.toBeUndefined();

    vi.restoreAllMocks();
  });

  it("rejects override in test", async () => {
    (process.env as Record<string, string>).NODE_ENV = "test";
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";
    process.env.SMTP_REJECT_UNAUTHORIZED = "false";

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/cannot be disabled/i);
  });

  it("cleans up connection after delivery failure", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const nodemailer = await import("nodemailer");
    const closeSpy = vi.fn();
    vi.spyOn(nodemailer.default, "createTransport").mockReturnValue({
      sendMail: vi.fn().mockRejectedValue(new Error("delivery failed")),
      close: closeSpy,
    } as any);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await expect(
      getStaffInvitationEmailAdapter().sendInvitation({
        to: "recipient@example.com",
        role: "STAFF",
        invitationUrl: "http://localhost/accept?token=abc",
        expiresAt: "2026-11-04T00:00:00.000Z",
      }),
    ).rejects.toThrow(/delivery failed/i);
    expect(closeSpy).toHaveBeenCalled();

    vi.restoreAllMocks();
  });

  it("creates transport with file access disabled", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const nodemailer = await import("nodemailer");
    const createTransportSpy = vi
      .spyOn(nodemailer.default, "createTransport")
      .mockReturnValue({
        sendMail: vi.fn().mockResolvedValue({}),
        close: vi.fn(),
      } as any);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await getStaffInvitationEmailAdapter().sendInvitation({
      to: "recipient@example.com",
      role: "STAFF",
      invitationUrl: "http://localhost/accept?token=abc",
      expiresAt: "2026-11-04T00:00:00.000Z",
    });

    expect(createTransportSpy).toHaveBeenCalledWith(
      expect.objectContaining({ disableFileAccess: true }),
    );

    vi.restoreAllMocks();
  });

  it("creates transport with url access disabled", async () => {
    process.env.SMTP_HOST = "127.0.0.1";
    process.env.SMTP_PORT = "1025";
    process.env.SMTP_FROM = "sender@example.com";

    const nodemailer = await import("nodemailer");
    const createTransportSpy = vi
      .spyOn(nodemailer.default, "createTransport")
      .mockReturnValue({
        sendMail: vi.fn().mockResolvedValue({}),
        close: vi.fn(),
      } as any);

    const { getStaffInvitationEmailAdapter } = await import("./email");
    await getStaffInvitationEmailAdapter().sendInvitation({
      to: "recipient@example.com",
      role: "STAFF",
      invitationUrl: "http://localhost/accept?token=abc",
      expiresAt: "2026-11-04T00:00:00.000Z",
    });

    expect(createTransportSpy).toHaveBeenCalledWith(
      expect.objectContaining({ disableUrlAccess: true }),
    );

    vi.restoreAllMocks();
  });
});
