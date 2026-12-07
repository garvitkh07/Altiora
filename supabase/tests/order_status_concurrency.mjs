import { randomUUID } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";

const LOCAL_DB_CONTAINER = "supabase_db_altiora-mvp";
const DEFAULT_RUNS = 5;
const PROCESS_TIMEOUT_MS = 30_000;

function fail(message) {
  throw new Error(message);
}

function assert(condition, message) {
  if (!condition) {
    fail(message);
  }
}

function sqlString(value) {
  return `'${String(value).replaceAll("'", "''")}'`;
}

function psqlArgs({ stopOnError = true } = {}) {
  return [
    "exec",
    "-i",
    LOCAL_DB_CONTAINER,
    "psql",
    "-X",
    "-q",
    "-v",
    `ON_ERROR_STOP=${stopOnError ? "1" : "0"}`,
    "-v",
    "VERBOSITY=verbose",
    "-U",
    "postgres",
    "-d",
    "postgres",
    "-At",
  ];
}

function localDatabaseIsRunning() {
  const result = spawnSync(
    "docker",
    ["ps", "--filter", `name=^/${LOCAL_DB_CONTAINER}$`, "--format", "{{.Names}}"],
    { encoding: "utf8", windowsHide: true },
  );

  if (result.error) {
    fail(`Could not inspect Docker: ${result.error.message}`);
  }

  assert(
    result.status === 0 && result.stdout.trim() === LOCAL_DB_CONTAINER,
    `Local Supabase database container ${LOCAL_DB_CONTAINER} is not running. Start the local Supabase stack first.`,
  );
}

function runPsql(sql, { stopOnError = true, timeoutMs = PROCESS_TIMEOUT_MS } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn("docker", psqlArgs({ stopOnError }), {
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
    });
    let stdout = "";
    let stderr = "";
    let settled = false;

    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });

    const timer = setTimeout(() => {
      if (settled) {
        return;
      }
      settled = true;
      child.kill();
      reject(new Error(`psql timed out after ${timeoutMs}ms`));
    }, timeoutMs);

    child.on("error", (error) => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);
      reject(error);
    });

    child.on("close", (code, signal) => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);

      if (stopOnError && code !== 0) {
        reject(new Error(`psql exited with code ${code ?? "unknown"}${signal ? ` (${signal})` : ""}: ${stderr || stdout}`));
        return;
      }

      resolve({ code, signal, stdout, stderr });
    });

    child.stdin.end(sql);
  });
}

function makeFixture() {
  const suffix = randomUUID().replaceAll("-", "");
  return {
    userId: randomUUID(),
    restaurantId: randomUUID(),
    membershipId: randomUUID(),
    tableId: randomUUID(),
    orderId: randomUUID(),
    restaurantSlug: `status-concurrency-${suffix.slice(0, 16)}`,
    tableToken: `status-concurrency-token-${suffix.slice(0, 16)}`,
  };
}

function setupSql(fixture) {
  return `
begin;
insert into auth.users (id, aud, role, email)
values (${sqlString(fixture.userId)}, 'authenticated', 'authenticated', ${sqlString(`${fixture.userId}@example.test`)});
insert into public.restaurants (id, name, slug, currency)
values (${sqlString(fixture.restaurantId)}, 'Status Concurrency', ${sqlString(fixture.restaurantSlug)}, 'INR');
insert into public.restaurant_members (id, restaurant_id, user_id, role, is_active)
values (${sqlString(fixture.membershipId)}, ${sqlString(fixture.restaurantId)}, ${sqlString(fixture.userId)}, 'OWNER', true);
insert into public.restaurant_tables (id, restaurant_id, label, qr_token)
values (${sqlString(fixture.tableId)}, ${sqlString(fixture.restaurantId)}, 'Concurrency Table', ${sqlString(fixture.tableToken)});
insert into public.orders (id, restaurant_id, table_id, status, subtotal_amount, tax_amount, total_amount)
values (${sqlString(fixture.orderId)}, ${sqlString(fixture.restaurantId)}, ${sqlString(fixture.tableId)}, 'NEW', 10, 0, 10);
commit;
`;
}

function participantSql(fixture) {
  return `
begin;
set local role authenticated;
select set_config('request.jwt.claim.sub', ${sqlString(fixture.userId)}, true);
select pg_backend_pid();
select order_id, order_number, status
from public.transition_order_status(
  ${sqlString(fixture.orderId)},
  'NEW'::public.order_status,
  'PREPARING'::public.order_status,
  null
);
commit;
`;
}

function cleanupSql(fixture) {
  return `
begin;
delete from public.orders where id = ${sqlString(fixture.orderId)};
delete from public.restaurant_members where id = ${sqlString(fixture.membershipId)};
delete from public.restaurants where id = ${sqlString(fixture.restaurantId)};
delete from auth.users where id = ${sqlString(fixture.userId)};
commit;
`;
}

function stateSql(fixture) {
  return `select status::text from public.orders where id = ${sqlString(fixture.orderId)};`;
}

function parseWorker(result) {
  const lines = result.stdout.split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  const backendPid = Number(lines.find((line) => /^\d+$/.test(line)));
  const succeeded = lines.some((line) => line.includes("|PREPARING"));
  const stale = result.stderr.includes("P0003") && result.stderr.includes("order status changed");

  assert(Number.isInteger(backendPid), `Worker did not return a backend PID: ${result.stdout}`);
  return { backendPid, succeeded, stale, stdout: result.stdout, stderr: result.stderr };
}

function parseRuns(argv) {
  const index = argv.indexOf("--runs");
  if (index === -1) {
    return DEFAULT_RUNS;
  }

  const value = Number(argv[index + 1]);
  assert(Number.isInteger(value) && value > 0 && value <= 100, "--runs must be an integer between 1 and 100");
  return value;
}

async function main() {
  const runs = parseRuns(process.argv.slice(2));
  localDatabaseIsRunning();

  for (let run = 1; run <= runs; run += 1) {
    const fixture = makeFixture();
    let setupComplete = false;

    try {
      await runPsql(setupSql(fixture));
      setupComplete = true;

      const results = await Promise.all([
        runPsql(participantSql(fixture), { stopOnError: false }),
        runPsql(participantSql(fixture), { stopOnError: false }),
      ]);
      const workers = results.map(parseWorker);
      const state = (await runPsql(stateSql(fixture))).stdout.trim();

      assert(new Set(workers.map((worker) => worker.backendPid)).size === 2, `run ${run}: workers did not use independent connections`);
      assert(
        workers.filter((worker) => worker.succeeded).length === 1,
        `run ${run}: exactly one transition must succeed; workers=${JSON.stringify(workers)}`,
      );
      assert(
        workers.filter((worker) => worker.stale).length === 1,
        `run ${run}: exactly one transition must be rejected as stale; workers=${JSON.stringify(workers)}`,
      );
      assert(state === "PREPARING", `run ${run}: final order state must be PREPARING, got ${state}`);

      console.log(`run ${run}/${runs}: PASS (one transition committed; one stale transition rejected; backend pids ${workers.map((worker) => worker.backendPid).join(", ")})`);
    } finally {
      if (setupComplete) {
        await runPsql(cleanupSql(fixture));
      }
    }
  }

  console.log(`Order-status concurrency test PASS: ${runs} run${runs === 1 ? "" : "s"} preserved a valid final state.`);
}

main().catch((error) => {
  console.error(`Order-status concurrency test FAIL: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
});
