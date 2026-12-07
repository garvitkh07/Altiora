import { randomUUID } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";

const LOCAL_DB_CONTAINER = "supabase_db_altiora-mvp";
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
    `Local Supabase database container ${LOCAL_DB_CONTAINER} is not running.`,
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

function lastJsonLine(stdout) {
  const line = stdout
    .split(/\r?\n/)
    .map((value) => value.trim())
    .filter(Boolean)
    .reverse()
    .find((value) => value.startsWith("{") && value.endsWith("}"));

  assert(line, `Worker did not return a JSON result: ${stdout}`);
  return JSON.parse(line);
}

function makeFixture() {
  const suffix = randomUUID().replaceAll("-", "");
  return {
    restaurantId: randomUUID(),
    categoryId: randomUUID(),
    menuItemId: randomUUID(),
    tableIds: [randomUUID(), randomUUID()],
    restaurantSlug: `rate-concurrency-${suffix.slice(0, 16)}`,
    tableTokens: [`rate-concurrency-token-a-${suffix.slice(0, 10)}`, `rate-concurrency-token-b-${suffix.slice(0, 10)}`],
  };
}

function setupSql(fixture, config) {
  return `
begin;
insert into public.restaurants (id, name, slug, currency)
values (${sqlString(fixture.restaurantId)}, 'Rate Limit Concurrency', ${sqlString(fixture.restaurantSlug)}, 'INR');
insert into public.categories (id, restaurant_id, name)
values (${sqlString(fixture.categoryId)}, ${sqlString(fixture.restaurantId)}, 'Rate Limit Category');
insert into public.menu_items (id, restaurant_id, category_id, name, price, is_veg, is_available)
values (${sqlString(fixture.menuItemId)}, ${sqlString(fixture.restaurantId)}, ${sqlString(fixture.categoryId)}, 'Rate Limit Item', 12.50, true, true);
insert into public.restaurant_tables (id, restaurant_id, label, qr_token)
values
  (${sqlString(fixture.tableIds[0])}, ${sqlString(fixture.restaurantId)}, 'Rate Table A', ${sqlString(fixture.tableTokens[0])}),
  (${sqlString(fixture.tableIds[1])}, ${sqlString(fixture.restaurantId)}, 'Rate Table B', ${sqlString(fixture.tableTokens[1])});
update public.public_order_rate_limit_config
set table_new_order_budget = ${config.table},
    restaurant_new_order_budget = ${config.restaurant},
    open_order_cap = ${config.open},
    replay_budget = 1000,
    invalid_qr_budget = 1000;
commit;
`;
}

function workerSql(fixture, participant, tableIndex) {
  const key = `rate-concurrent-${participant}-${randomUUID().replaceAll("-", "")}`;
  return {
    key,
    sql: `
begin;
set local role anon;
select json_build_object(
  'order_id', order_id,
  'replayed', replayed,
  'rate_limited', rate_limited,
  'rejection_code', rejection_code
)::text
from public.create_order(
  ${sqlString(fixture.restaurantSlug)},
  ${sqlString(fixture.tableTokens[tableIndex])},
  jsonb_build_array(jsonb_build_object('menu_item_id', ${sqlString(fixture.menuItemId)}, 'quantity', 1)),
  null,
  ${sqlString(key)}
);
commit;
`,
  };
}

function cleanupSql(fixture) {
  return `
begin;
delete from public.orders where restaurant_id = ${sqlString(fixture.restaurantId)};
delete from public.restaurants where id = ${sqlString(fixture.restaurantId)};
update public.public_order_rate_limit_config
set window_minutes = 10,
    table_new_order_budget = 3,
    restaurant_new_order_budget = 12,
    open_order_cap = 3,
    replay_budget = 20,
    invalid_qr_budget = 10;
commit;
`;
}

async function runScenario(name, config, expectedRejection, tableSelector) {
  const fixture = makeFixture();
  await runPsql(setupSql(fixture, config));

  try {
    const workers = await Promise.all(
      Array.from({ length: 6 }, (_, index) => {
        const request = workerSql(fixture, index + 1, tableSelector(index));
        return runPsql(request.sql, { stopOnError: false });
      }),
    );
    const results = workers.map((result) => lastJsonLine(result.stdout));
    const successes = results.filter((result) => result.order_id && result.rate_limited === false);
    const rejections = results.filter((result) => result.rejection_code === expectedRejection);

    assert(successes.length === 2, `${name}: expected exactly two successful orders, got ${JSON.stringify(results)}`);
    assert(rejections.length === 4, `${name}: expected four ${expectedRejection} results, got ${JSON.stringify(results)}`);

    console.log(`${name}: PASS (2 successful orders, 4 ${expectedRejection} rejections)`);
  } finally {
    await runPsql(cleanupSql(fixture));
  }
}

async function main() {
  localDatabaseIsRunning();

  await runScenario(
    "table budget",
    { table: 2, restaurant: 100, open: 100 },
    "TABLE_RATE_LIMITED",
    () => 0,
  );
  await runScenario(
    "restaurant budget",
    { table: 100, restaurant: 2, open: 100 },
    "RESTAURANT_RATE_LIMITED",
    (index) => index % 2,
  );
  await runScenario(
    "open-order cap",
    { table: 100, restaurant: 100, open: 2 },
    "OPEN_ORDER_CAP",
    () => 0,
  );

  console.log("Public-order rate-limit concurrency test PASS: table, restaurant, and open-order caps held under concurrent requests.");
}

main().catch((error) => {
  console.error(`Public-order rate-limit concurrency test FAIL: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
});
