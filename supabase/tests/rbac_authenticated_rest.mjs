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

function psqlArgs() {
  return [
    "exec",
    "-i",
    LOCAL_DB_CONTAINER,
    "psql",
    "-X",
    "-q",
    "-v",
    "ON_ERROR_STOP=1",
    "-U",
    "postgres",
    "-d",
    "postgres",
    "-At",
  ];
}

function parseEnvironmentOutput(output) {
  const values = {};

  for (const line of output.split(/\r?\n/)) {
    const equalsIndex = line.indexOf("=");
    if (equalsIndex <= 0) {
      continue;
    }

    const name = line.slice(0, equalsIndex).trim();
    let value = line.slice(equalsIndex + 1).trim();
    if (value.startsWith('"') && value.endsWith('"')) {
      value = value.slice(1, -1);
    }
    values[name] = value;
  }

  return values;
}

function getLocalSupabaseEnvironment() {
  const statusCommand = process.platform === "win32"
    ? process.env.ComSpec || "cmd.exe"
    : "npx";
  const statusArgs = process.platform === "win32"
    ? ["/d", "/s", "/c", "npx supabase status -o env"]
    : ["supabase", "status", "-o", "env"];
  const result = spawnSync(statusCommand, statusArgs, {
    encoding: "utf8",
    windowsHide: true,
  });

  if (result.error || result.status !== 0) {
    fail("Local Supabase status could not be read; refusing to run the authenticated REST test.");
  }

  const values = parseEnvironmentOutput(result.stdout);
  const apiUrlValue = values.API_URL;
  const anonKey = values.ANON_KEY;
  assert(apiUrlValue && anonKey, "Local Supabase status did not provide the required local API settings.");

  let apiUrl;
  try {
    apiUrl = new URL(apiUrlValue);
  } catch {
    fail("Local Supabase API_URL is not a valid URL.");
  }

  const loopbackHosts = new Set(["127.0.0.1", "localhost", "::1"]);
  assert(
    apiUrl.protocol === "http:" && loopbackHosts.has(apiUrl.hostname),
    "Refusing to run the authenticated REST test against a non-loopback Supabase API.",
  );

  return {
    apiUrl: apiUrl.toString().replace(/\/$/, ""),
    anonKey,
  };
}

function runPsql(sql, timeoutMs = PROCESS_TIMEOUT_MS) {
  return new Promise((resolve, reject) => {
    const child = spawn("docker", psqlArgs(), {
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

      if (code !== 0) {
        reject(new Error(`psql failed with code ${code ?? "unknown"}${signal ? ` (${signal})` : ""}`));
        return;
      }

      resolve({ stdout, stderr });
    });

    child.stdin.end(sql);
  });
}

async function createAuthUser(local, email, password) {
  const signupResponse = await fetch(`${local.apiUrl}/auth/v1/signup`, {
    method: "POST",
    headers: {
      apikey: local.anonKey,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ email, password }),
  });

  if (!signupResponse.ok) {
    throw new Error("Local Auth signup failed for a generated fixture user.");
  }

  const tokenResponse = await fetch(`${local.apiUrl}/auth/v1/token?grant_type=password`, {
    method: "POST",
    headers: {
      apikey: local.anonKey,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ email, password }),
  });

  if (!tokenResponse.ok) {
    throw new Error("Local Auth password sign-in failed for a generated fixture user.");
  }

  const body = await tokenResponse.json();
  assert(
    typeof body.access_token === "string" && typeof body.user?.id === "string",
    "Local Auth did not return a usable fixture session.",
  );

  return {
    id: body.user.id,
    token: body.access_token,
  };
}

function setupSql(fixture) {
  const membershipRows = Object.entries(fixture.memberships)
    .map(([name, membership]) => `(
      ${sqlString(membership.id)},
      ${sqlString(membership.restaurantId)},
      ${sqlString(fixture.users[name].id)},
      ${sqlString(membership.role)},
      true
    )`)
    .join(",\n");

  const overrides = [
    ["ordersDenied", "orders.view", "DENY"],
    ["ordersViewer", "staff.deactivate", "ALLOW"],
    ["menuViewer", "menu.view", "ALLOW"],
    ["menuManager", "menu.view", "ALLOW"],
    ["menuManager", "menu.manage", "ALLOW"],
    ["priceManager", "menu.view", "ALLOW"],
    ["priceManager", "menu.manage", "ALLOW"],
    ["priceManager", "menu.price.manage", "ALLOW"],
    ["menuDenied", "menu.view", "DENY"],
  ]
    .map(([userName, permissionKey, effect]) => `(
      ${sqlString(fixture.restaurantAId)},
      ${sqlString(fixture.memberships[userName].id)},
      ${sqlString(permissionKey)},
      ${sqlString(effect)},
      ${sqlString(fixture.memberships.owner.id)},
      ${sqlString(`${effect} ${permissionKey} for REST boundary regression`)}
    )`)
    .join(",\n");

  return `
begin;

insert into public.restaurants (id, name, slug, currency)
values
  (${sqlString(fixture.restaurantAId)}, 'REST Boundary Tenant A', ${sqlString(fixture.restaurantASlug)}, 'INR'),
  (${sqlString(fixture.restaurantBId)}, 'REST Boundary Tenant B', ${sqlString(fixture.restaurantBSlug)}, 'USD');

insert into public.restaurant_members (id, restaurant_id, user_id, role, is_active)
values
${membershipRows};

insert into public.categories (id, restaurant_id, name, description, sort_order, is_active)
values
  (${sqlString(fixture.categoryAId)}, ${sqlString(fixture.restaurantAId)}, 'REST Category A', 'Boundary category A', 1, true),
  (${sqlString(fixture.categoryBId)}, ${sqlString(fixture.restaurantBId)}, 'REST Category B', 'Boundary category B', 1, true);

insert into public.menu_items (
  id, restaurant_id, category_id, name, description, price, original_price,
  is_veg, is_available, sort_order
)
values
  (${sqlString(fixture.menuItemAId)}, ${sqlString(fixture.restaurantAId)}, ${sqlString(fixture.categoryAId)}, 'REST Item A', 'Boundary item A', 10.00, 12.00, true, true, 1),
  (${sqlString(fixture.menuItemBId)}, ${sqlString(fixture.restaurantBId)}, ${sqlString(fixture.categoryBId)}, 'REST Item B', 'Boundary item B', 20.00, null, false, true, 1);

insert into public.restaurant_tables (id, restaurant_id, label, qr_token, is_active)
values
  (${sqlString(fixture.tableAId)}, ${sqlString(fixture.restaurantAId)}, 'REST A', ${sqlString(fixture.tableAToken)}, true),
  (${sqlString(fixture.tableBId)}, ${sqlString(fixture.restaurantBId)}, 'REST B', ${sqlString(fixture.tableBToken)}, true);

insert into public.orders (
  id, restaurant_id, table_id, status, subtotal_amount, tax_amount, total_amount
)
values
  (${sqlString(fixture.orderAId)}, ${sqlString(fixture.restaurantAId)}, ${sqlString(fixture.tableAId)}, 'NEW', 10.00, 0, 10.00),
  (${sqlString(fixture.orderBId)}, ${sqlString(fixture.restaurantBId)}, ${sqlString(fixture.tableBId)}, 'NEW', 20.00, 0, 20.00);

insert into public.order_items (
  id, order_id, restaurant_id, menu_item_id, item_name_snapshot,
  unit_price_snapshot, quantity, line_total
)
values
  (${sqlString(fixture.orderItemAId)}, ${sqlString(fixture.orderAId)}, ${sqlString(fixture.restaurantAId)}, ${sqlString(fixture.menuItemAId)}, 'REST Item A', 10.00, 1, 10.00),
  (${sqlString(fixture.orderItemBId)}, ${sqlString(fixture.orderBId)}, ${sqlString(fixture.restaurantBId)}, ${sqlString(fixture.menuItemBId)}, 'REST Item B', 20.00, 1, 20.00);

insert into public.restaurant_member_permission_overrides (
  restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason
)
values
${overrides};

commit;
`;
}

function cleanupSql(fixture) {
  const userIds = Object.values(fixture.users)
    .map((user) => sqlString(user.id))
    .join(", ");

  return `
begin;
delete from public.orders
where restaurant_id in (${sqlString(fixture.restaurantAId)}, ${sqlString(fixture.restaurantBId)});
delete from public.restaurants
where id in (${sqlString(fixture.restaurantAId)}, ${sqlString(fixture.restaurantBId)});
delete from auth.users
where id in (${userIds});
commit;
`;
}

async function restRequest(local, token, path, options = {}) {
  const headers = {
    apikey: local.anonKey,
    Accept: "application/json",
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
    ...(options.body ? { "Content-Type": "application/json" } : {}),
    ...(options.prefer ? { Prefer: options.prefer } : {}),
  };

  const response = await fetch(`${local.apiUrl}/rest/v1/${path}`, {
    method: options.method || "GET",
    headers,
    body: options.body ? JSON.stringify(options.body) : undefined,
  });
  const text = await response.text();
  let body = null;

  try {
    body = text ? JSON.parse(text) : null;
  } catch {
    body = null;
  }

  return { response, body };
}

function rows(result) {
  return Array.isArray(result.body) ? result.body : [];
}

function assertMutationDenied(result, label) {
  assert(!result.response.ok, `${label}: an unauthorized mutation unexpectedly succeeded`);
}

async function assertReadRows(local, token, path, expectedCount, label) {
  const result = await restRequest(local, token, path);
  assert(result.response.ok, `${label}: REST read returned HTTP ${result.response.status}`);
  assert(rows(result).length === expectedCount, `${label}: expected ${expectedCount} rows, received ${rows(result).length}`);
  return result;
}

async function assertMembershipState(local, token, membershipId, expected, label) {
  const result = await assertReadRows(
    local,
    token,
    `restaurant_members?select=id,user_id,role,restaurant_id,is_active&id=eq.${membershipId}`,
    1,
    label,
  );
  const membership = result.body[0];

  assert(membership.id === membershipId, `${label}: returned the wrong membership`);
  assert(membership.user_id === expected.userId, `${label}: user_id changed`);
  assert(membership.role === expected.role, `${label}: role changed to ${membership.role}`);
  assert(membership.restaurant_id === expected.restaurantId, `${label}: restaurant_id changed`);
  assert(membership.is_active === expected.isActive, `${label}: is_active changed to ${membership.is_active}`);
}

async function assertMembershipIds(local, token, restaurantId, expectedIds, label) {
  const result = await assertReadRows(
    local,
    token,
    `restaurant_members?select=id&restaurant_id=eq.${restaurantId}`,
    expectedIds.length,
    label,
  );
  const expected = new Set(expectedIds);
  const actual = result.body.map((membership) => membership.id);

  assert(
    actual.every((membershipId) => expected.has(membershipId)),
    `${label}: an unintended membership row was created or an expected row disappeared`,
  );
}

async function assertNoMembershipForUser(local, token, restaurantId, userId, label) {
  await assertReadRows(
    local,
    token,
    `restaurant_members?select=id&restaurant_id=eq.${restaurantId}&user_id=eq.${userId}`,
    0,
    label,
  );
}

function makeFixture() {
  const suffix = randomUUID().replaceAll("-", "").slice(0, 16);
  const userNames = [
    "owner",
    "ordersViewer",
    "ordersDenied",
    "menuViewer",
    "menuManager",
    "priceManager",
    "menuDenied",
    "crossTenant",
    "invitee",
    "managerTarget",
  ];

  return {
    suffix,
    userNames,
    users: {},
    restaurantAId: randomUUID(),
    restaurantBId: randomUUID(),
    restaurantASlug: `rbac-rest-a-${suffix}`,
    restaurantBSlug: `rbac-rest-b-${suffix}`,
    categoryAId: randomUUID(),
    categoryBId: randomUUID(),
    menuItemAId: randomUUID(),
    menuItemBId: randomUUID(),
    tableAId: randomUUID(),
    tableBId: randomUUID(),
    tableAToken: `rbac-rest-token-a-${suffix}`,
    tableBToken: `rbac-rest-token-b-${suffix}`,
    orderAId: randomUUID(),
    orderBId: randomUUID(),
    orderItemAId: randomUUID(),
    orderItemBId: randomUUID(),
    memberships: {},
  };
}

async function run() {
  const local = getLocalSupabaseEnvironment();
  const fixture = makeFixture();
  const password = `Altiora-Rest-Boundary-${fixture.suffix}!`;

  try {
    for (const userName of fixture.userNames) {
      const email = `rbac-rest-${userName}-${fixture.suffix}@example.test`;
      fixture.users[userName] = await createAuthUser(local, email, password);
    }

    const memberships = [
      ["owner", fixture.restaurantAId, "OWNER"],
      ["ordersViewer", fixture.restaurantAId, "STAFF"],
      ["ordersDenied", fixture.restaurantAId, "STAFF"],
      ["menuViewer", fixture.restaurantAId, "STAFF"],
      ["menuManager", fixture.restaurantAId, "STAFF"],
      ["priceManager", fixture.restaurantAId, "STAFF"],
      ["menuDenied", fixture.restaurantAId, "MANAGER"],
      ["managerTarget", fixture.restaurantAId, "MANAGER"],
      ["crossTenant", fixture.restaurantBId, "STAFF"],
    ];

    for (const [userName, restaurantId, role] of memberships) {
      fixture.memberships[userName] = {
        id: randomUUID(),
        restaurantId,
        role,
      };
    }

    await runPsql(setupSql(fixture));

    const restaurantAMembershipIds = Object.values(fixture.memberships)
      .filter((membership) => membership.restaurantId === fixture.restaurantAId)
      .map((membership) => membership.id);

    const ownerToken = fixture.users.owner.token;
    const ordersViewerToken = fixture.users.ordersViewer.token;
    const ordersDeniedToken = fixture.users.ordersDenied.token;
    const menuViewerToken = fixture.users.menuViewer.token;
    const menuManagerToken = fixture.users.menuManager.token;
    const priceManagerToken = fixture.users.priceManager.token;
    const menuDeniedToken = fixture.users.menuDenied.token;
    const crossTenantToken = fixture.users.crossTenant.token;

    await assertReadRows(
      local,
      ordersViewerToken,
      `orders?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "orders.view member can read tenant orders",
    );
    await assertReadRows(
      local,
      ordersDeniedToken,
      `orders?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      0,
      "orders.view DENY blocks direct order reads",
    );
    await assertReadRows(
      local,
      crossTenantToken,
      `order_items?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      0,
      "cross-tenant order-item reads are denied",
    );

    await assertReadRows(
      local,
      menuViewerToken,
      `categories?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "menu.view member can read categories",
    );
    await assertReadRows(
      local,
      menuViewerToken,
      `menu_items?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "menu.view member can read menu items",
    );
    await assertReadRows(
      local,
      menuDeniedToken,
      `categories?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      0,
      "menu.view DENY blocks direct category reads",
    );
    await assertReadRows(
      local,
      menuDeniedToken,
      `menu_items?select=id,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      0,
      "menu.view DENY blocks direct menu-item reads",
    );

    const deniedCategoryInsert = await restRequest(local, menuViewerToken, "categories", {
      method: "POST",
      prefer: "return=representation",
      body: {
        restaurant_id: fixture.restaurantAId,
        name: "Unauthorized category",
        sort_order: 99,
        is_active: true,
      },
    });
    assertMutationDenied(deniedCategoryInsert, "menu.view-only category insert");

    const deniedCategoryUpdate = await restRequest(
      local,
      menuViewerToken,
      `categories?id=eq.${fixture.categoryAId}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { name: "Unauthorized category update" },
      },
    );
    assert(
      !deniedCategoryUpdate.response.ok || rows(deniedCategoryUpdate).length === 0,
      "menu.view-only category update returned a mutated row",
    );

    const deniedCategoryDelete = await restRequest(
      local,
      menuViewerToken,
      `categories?id=eq.${fixture.categoryAId}`,
      { method: "DELETE", prefer: "return=representation" },
    );
    assert(
      !deniedCategoryDelete.response.ok || rows(deniedCategoryDelete).length === 0,
      "menu.view-only category delete returned a deleted row",
    );

    const deniedMenuItemInsert = await restRequest(local, menuViewerToken, "menu_items", {
      method: "POST",
      prefer: "return=representation",
      body: {
        restaurant_id: fixture.restaurantAId,
        category_id: fixture.categoryAId,
        name: "Unauthorized item",
        price: 9.99,
        is_veg: true,
        is_available: true,
        sort_order: 99,
      },
    });
    assertMutationDenied(deniedMenuItemInsert, "menu.view-only menu-item insert");

    const deniedMenuItemUpdate = await restRequest(
      local,
      menuViewerToken,
      `menu_items?id=eq.${fixture.menuItemAId}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { name: "Unauthorized item update" },
      },
    );
    assert(
      !deniedMenuItemUpdate.response.ok || rows(deniedMenuItemUpdate).length === 0,
      "menu.view-only menu-item update returned a mutated row",
    );

    const deniedMenuItemDelete = await restRequest(
      local,
      menuViewerToken,
      `menu_items?id=eq.${fixture.menuItemAId}`,
      { method: "DELETE", prefer: "return=representation" },
    );
    assert(
      !deniedMenuItemDelete.response.ok || rows(deniedMenuItemDelete).length === 0,
      "menu.view-only menu-item delete returned a deleted row",
    );

    const categoryAfterDeniedWrites = await assertReadRows(
      local,
      menuViewerToken,
      `categories?select=id,name&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "denied category writes leave the row intact",
    );
    assert(categoryAfterDeniedWrites.body[0].name === "REST Category A", "denied category writes changed the category");

    const itemAfterDeniedWrites = await assertReadRows(
      local,
      menuViewerToken,
      `menu_items?select=id,name,price&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "denied menu-item writes leave the row intact",
    );
    assert(itemAfterDeniedWrites.body[0].name === "REST Item A", "denied menu-item writes changed the item name");
    assert(Number(itemAfterDeniedWrites.body[0].price) === 10, "denied menu-item writes changed the item price");

    const categoryInsert = await restRequest(local, menuManagerToken, "categories", {
      method: "POST",
      prefer: "return=representation",
      body: {
        restaurant_id: fixture.restaurantAId,
        name: "Authorized category",
        sort_order: 2,
        is_active: true,
      },
    });
    assert(categoryInsert.response.ok, "menu.manage member could not create a category");

    const menuNameUpdate = await restRequest(
      local,
      menuManagerToken,
      `menu_items?id=eq.${fixture.menuItemAId}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { name: "Authorized item name" },
      },
    );
    assert(menuNameUpdate.response.ok, "menu.manage member could not update a non-price menu field");

    const unauthorizedPriceUpdate = await restRequest(
      local,
      menuManagerToken,
      `menu_items?id=eq.${fixture.menuItemAId}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { price: 11.5, original_price: 13.5 },
      },
    );
    assertMutationDenied(unauthorizedPriceUpdate, "menu.manage without menu.price.manage price update");

    const unauthorizedPricedInsert = await restRequest(local, menuManagerToken, "menu_items", {
      method: "POST",
      prefer: "return=representation",
      body: {
        restaurant_id: fixture.restaurantAId,
        category_id: fixture.categoryAId,
        name: "Unauthorized priced item",
        price: 15.25,
        is_veg: false,
        is_available: true,
        sort_order: 3,
      },
    });
    assertMutationDenied(unauthorizedPricedInsert, "menu.manage without menu.price.manage item insert");

    const authorizedPriceUpdate = await restRequest(
      local,
      priceManagerToken,
      `menu_items?id=eq.${fixture.menuItemAId}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { price: 11.5, original_price: 13.5 },
      },
    );
    assert(authorizedPriceUpdate.response.ok, "menu.price.manage member could not update a menu price");

    const itemAfterPriceChecks = await assertReadRows(
      local,
      priceManagerToken,
      `menu_items?select=id,name,price,original_price&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "price check final read",
    );
    assert(itemAfterPriceChecks.body[0].name === "Authorized item name", "authorized non-price update was not retained");
    assert(Number(itemAfterPriceChecks.body[0].price) === 11.5, "authorized price update was not retained");
    assert(Number(itemAfterPriceChecks.body[0].original_price) === 13.5, "authorized original-price update was not retained");

    const selfMembership = await assertReadRows(
      local,
      menuViewerToken,
      `restaurant_members?select=id,user_id,role,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      1,
      "member without staff.view sees only self membership",
    );
    assert(selfMembership.body[0].user_id === fixture.users.menuViewer.id, "self-membership exception exposed another member");

    await assertReadRows(
      local,
      ownerToken,
      `restaurant_members?select=id,user_id,role,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      8,
      "staff.view member can read tenant memberships",
    );
    await assertReadRows(
      local,
      crossTenantToken,
      `restaurant_members?select=id,user_id,role,restaurant_id&restaurant_id=eq.${fixture.restaurantAId}`,
      0,
      "cross-tenant membership reads are denied",
    );

    const roleUpdate = await restRequest(
      local,
      ownerToken,
      `restaurant_members?id=eq.${fixture.memberships.ordersViewer.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { role: "MANAGER" },
      },
    );
    assertMutationDenied(roleUpdate, "direct membership role promotion");
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.ordersViewer.id,
      {
        userId: fixture.users.ordersViewer.id,
        role: "STAFF",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected direct membership role promotion leaves the target unchanged",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected direct membership role promotion leaves membership rows unchanged",
    );

    const tenantUpdate = await restRequest(
      local,
      ownerToken,
      `restaurant_members?id=eq.${fixture.memberships.ordersDenied.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { restaurant_id: fixture.restaurantBId },
      },
    );
    assertMutationDenied(tenantUpdate, "direct membership tenant reassignment");
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.ordersDenied.id,
      {
        userId: fixture.users.ordersDenied.id,
        role: "STAFF",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected direct membership tenant reassignment leaves the target unchanged",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected direct membership tenant reassignment leaves membership rows unchanged",
    );

    const managerInsert = await restRequest(local, ownerToken, "restaurant_members", {
      method: "POST",
      prefer: "return=representation",
      body: {
        restaurant_id: fixture.restaurantAId,
        user_id: fixture.users.invitee.id,
        role: "MANAGER",
        is_active: true,
      },
    });
    assertMutationDenied(managerInsert, "direct manager-role invitation");
    await assertNoMembershipForUser(
      local,
      ownerToken,
      fixture.restaurantAId,
      fixture.users.invitee.id,
      "rejected direct manager-role invitation creates no membership",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected direct manager-role invitation leaves membership rows unchanged",
    );

    const staffInsert = await restRequest(local, ownerToken, "restaurant_members", {
      method: "POST",
      prefer: "return=representation",
      body: {
        restaurant_id: fixture.restaurantAId,
        user_id: fixture.users.invitee.id,
        role: "STAFF",
        is_active: true,
      },
    });
    assertMutationDenied(staffInsert, "direct arbitrary STAFF invitation");
    await assertNoMembershipForUser(
      local,
      ownerToken,
      fixture.restaurantAId,
      fixture.users.invitee.id,
      "rejected direct STAFF invitation creates no membership",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected direct STAFF invitation leaves membership rows unchanged",
    );

    const managerDeactivation = await restRequest(
      local,
      menuDeniedToken,
      `restaurant_members?id=eq.${fixture.memberships.ordersViewer.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      managerDeactivation.response.ok && rows(managerDeactivation).length === 1,
      `MANAGER could not deactivate an eligible STAFF membership (HTTP ${managerDeactivation.response.status}; body ${JSON.stringify(managerDeactivation.body)})`,
    );

    const staffDeactivation = await restRequest(
      local,
      ordersViewerToken,
      `restaurant_members?id=eq.${fixture.memberships.menuViewer.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      !staffDeactivation.response.ok || rows(staffDeactivation).length === 0,
      "STAFF with a staff.deactivate override deactivated another STAFF membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.menuViewer.id,
      {
        userId: fixture.users.menuViewer.id,
        role: "STAFF",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected STAFF deactivation leaves the target active",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected STAFF deactivation leaves membership rows unchanged",
    );

    const managerTargetDeactivation = await restRequest(
      local,
      menuDeniedToken,
      `restaurant_members?id=eq.${fixture.memberships.managerTarget.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      !managerTargetDeactivation.response.ok || rows(managerTargetDeactivation).length === 0,
      "MANAGER deactivated another MANAGER membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.managerTarget.id,
      {
        userId: fixture.users.managerTarget.id,
        role: "MANAGER",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected MANAGER-to-MANAGER deactivation leaves the target active",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected MANAGER-to-MANAGER deactivation leaves membership rows unchanged",
    );

    const ownerTargetDeactivation = await restRequest(
      local,
      menuDeniedToken,
      `restaurant_members?id=eq.${fixture.memberships.owner.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      !ownerTargetDeactivation.response.ok || rows(ownerTargetDeactivation).length === 0,
      "MANAGER deactivated an OWNER membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.owner.id,
      {
        userId: fixture.users.owner.id,
        role: "OWNER",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected MANAGER-to-OWNER deactivation leaves the OWNER active",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected MANAGER-to-OWNER deactivation leaves membership rows unchanged",
    );

    const selfDeactivation = await restRequest(
      local,
      menuDeniedToken,
      `restaurant_members?id=eq.${fixture.memberships.menuDenied.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      !selfDeactivation.response.ok || rows(selfDeactivation).length === 0,
      "MANAGER deactivated their own membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.menuDenied.id,
      {
        userId: fixture.users.menuDenied.id,
        role: "MANAGER",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected MANAGER self-deactivation leaves the actor active",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected MANAGER self-deactivation leaves membership rows unchanged",
    );

    const managerReactivation = await restRequest(
      local,
      menuDeniedToken,
      `restaurant_members?id=eq.${fixture.memberships.ordersViewer.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: true },
      },
    );
    assert(
      !managerReactivation.response.ok || rows(managerReactivation).length === 0,
      "staff.deactivate reactivated an inactive membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.ordersViewer.id,
      {
        userId: fixture.users.ordersViewer.id,
        role: "STAFF",
        restaurantId: fixture.restaurantAId,
        isActive: false,
      },
      "rejected membership reactivation leaves the target inactive",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected membership reactivation leaves membership rows unchanged",
    );

    const ownerDeactivatesManager = await restRequest(
      local,
      ownerToken,
      `restaurant_members?id=eq.${fixture.memberships.managerTarget.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      ownerDeactivatesManager.response.ok && rows(ownerDeactivatesManager).length === 1,
      "OWNER could not deactivate an eligible MANAGER membership",
    );

    const ownerSelfDeactivation = await restRequest(
      local,
      ownerToken,
      `restaurant_members?id=eq.${fixture.memberships.owner.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      !ownerSelfDeactivation.response.ok || rows(ownerSelfDeactivation).length === 0,
      "OWNER deactivated their own membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.owner.id,
      {
        userId: fixture.users.owner.id,
        role: "OWNER",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected OWNER self-deactivation leaves the actor active",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected OWNER self-deactivation leaves membership rows unchanged",
    );

    const crossTenantDeactivation = await restRequest(
      local,
      crossTenantToken,
      `restaurant_members?id=eq.${fixture.memberships.ordersDenied.id}`,
      {
        method: "PATCH",
        prefer: "return=representation",
        body: { is_active: false },
      },
    );
    assert(
      !crossTenantDeactivation.response.ok || rows(crossTenantDeactivation).length === 0,
      "cross-tenant caller deactivated a membership",
    );
    await assertMembershipState(
      local,
      ownerToken,
      fixture.memberships.ordersDenied.id,
      {
        userId: fixture.users.ordersDenied.id,
        role: "STAFF",
        restaurantId: fixture.restaurantAId,
        isActive: true,
      },
      "rejected cross-tenant deactivation leaves the target active",
    );
    await assertMembershipIds(
      local,
      ownerToken,
      fixture.restaurantAId,
      restaurantAMembershipIds,
      "rejected cross-tenant deactivation leaves membership rows unchanged",
    );

    const membershipState = await assertReadRows(
      local,
      ownerToken,
      `restaurant_members?select=id,user_id,role,is_active&restaurant_id=eq.${fixture.restaurantAId}`,
      8,
      "membership state after deactivation checks",
    );
    const stateByMembership = new Map(membershipState.body.map((row) => [row.id, row]));
    assert(stateByMembership.get(fixture.memberships.ordersViewer.id)?.is_active === false, "STAFF target was not deactivated");
    assert(stateByMembership.get(fixture.memberships.menuViewer.id)?.is_active === true, "rejected STAFF deactivation changed the target");
    assert(stateByMembership.get(fixture.memberships.ordersDenied.id)?.is_active === true, "rejected cross-tenant deactivation changed the target");
    assert(stateByMembership.get(fixture.memberships.managerTarget.id)?.is_active === false, "OWNER MANAGER target was not deactivated");
    assert(stateByMembership.get(fixture.memberships.owner.id)?.is_active === true, "OWNER was deactivated");
    assert(stateByMembership.get(fixture.memberships.menuDenied.id)?.is_active === true, "MANAGER self-membership was deactivated");
    assert(
      !membershipState.body.some((row) => row.user_id === fixture.users.invitee.id),
      "rejected arbitrary invitation changed membership state",
    );

    const unauthenticatedOrders = await restRequest(
      local,
      null,
      `orders?select=id&restaurant_id=eq.${fixture.restaurantAId}`,
    );
    assert(
      !unauthenticatedOrders.response.ok || rows(unauthenticatedOrders).length === 0,
      "unauthenticated order read unexpectedly returned tenant rows",
    );

    console.log("orders.view allow/DENY and cross-tenant order-item reads: PASS");
    console.log("menu.view, menu.manage, and menu.price.manage REST enforcement: PASS");
    console.log("staff.view self-access, invite/deactivate, and role-promotion protection: PASS");
    console.log("authenticated REST RBAC boundary test PASS");
  } finally {
    if (Object.keys(fixture.users).length > 0) {
      await runPsql(cleanupSql(fixture));
    }
  }
}

run().catch((error) => {
  console.error(`Authenticated REST RBAC test FAIL: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
});
