import {
  createDirectus,
  rest,
  authentication,
  readMe,
  readPolicies,
  readRoles,
  readPermissions,
  createRole,
  createPolicy,
  updateRole,
  createPermission,
} from '@directus/sdk';

const client = createDirectus('http://127.0.0.1:8055')
  .with(authentication('json'))
  .with(rest());

const roleId = '64f31dc8-7465-4416-b1eb-ef6efd990de9';
const policyId = '9f7f3f4c-bb3a-4c0e-9a2d-2f0e7e4d9b01';

const collections = ['logo', 'color', 'examples', 'site_info', 'homepage', 'links', 'resource_sections', 'gene_link_templates'];
const actions = ['create', 'read', 'update', 'delete'];

async function exists(reader, id) {
  const rows = await client.request(reader({ filter: { id: { _eq: id } }, limit: 1 }));
  return rows.length > 0;
}

async function ensurePolicy() {
  if (await exists(readPolicies, policyId)) return;
  console.log('Creating policy...');
  await client.request(createPolicy({
    id: policyId,
    name: 'Content Manager Policy',
    icon: 'supervised_user_circle',
    description: 'Policy granting app access',
    app_access: true,
    admin_access: false,
  }));
}

async function ensureRole() {
  if (await exists(readRoles, roleId)) return;
  console.log('Creating role...');
  await client.request(createRole({
    id: roleId,
    name: 'Content Manager',
    icon: 'supervised_user_circle',
    description: 'Automatically created role for multi-species content management',
  }));
}

async function grant(policy, grantedCollections, grantedActions) {
  const rows = await client.request(
    readPermissions({
      filter: { policy: { _eq: policy } },
      fields: ['collection', 'action'],
      limit: -1,
    }),
  );
  const have = new Set(rows.map((row) => `${row.collection}|${row.action}`));
  const missing = [];
  for (const collection of grantedCollections) {
    for (const action of grantedActions) {
      if (!have.has(`${collection}|${action}`)) missing.push({ collection, action });
    }
  }
  if (missing.length === 0) return;
  console.log(`Granting ${missing.length} permission(s)...`);
  await Promise.all(
    missing.map(({ collection, action }) =>
      client.request(createPermission({ collection, action, fields: ['*'], policy })),
    ),
  );
}

async function run() {
  console.log('Logging in as admin...');
  await client.login({
    email: process.env.ADMIN_EMAIL,
    password: process.env.ADMIN_PASSWORD,
  });

  const me = await client.request(readMe({ fields: ['*', 'role.*'] }));
  console.log('Logged in as', me.email);

  await ensurePolicy();
  await ensureRole();

  console.log('Attach policy to role...');
  await client.request(updateRole(roleId, { policies: [{ policy: policyId }] }));

  await grant(policyId, collections.concat(['directus_folders', 'directus_files']), actions);

  const publicPolicies = await client.request(
    readPolicies({
      filter: { name: { _contains: 'public' } },
      limit: 1,
    }),
  );
  if (publicPolicies.length === 0) {
    throw new Error('Public policy was not found');
  }
  await grant(publicPolicies[0].id, collections.concat(['directus_files']), ['read']);

  if (!(await exists(readRoles, roleId))) {
    throw new Error(`Role ${roleId} is missing after bootstrap`);
  }
  if (!(await exists(readPolicies, policyId))) {
    throw new Error(`Policy ${policyId} is missing after bootstrap`);
  }

  console.log('Bootstrap complete');
  client.stopRefreshing();
}

run().catch((err) => {
  console.error(err);
  client.stopRefreshing();
  process.exit(1);
});
