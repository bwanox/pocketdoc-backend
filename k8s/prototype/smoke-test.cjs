// Synthetic smoke test for the users-service Kubernetes prototype.
// Requires BASE_URL, JWT_SECRET and BACKEND_ROOT in the environment.
const assert = require('node:assert/strict');
const jwt = require(`${process.env.BACKEND_ROOT}/node_modules/jsonwebtoken`);

const base = process.env.BASE_URL;
if (!base || !process.env.JWT_SECRET || !process.env.BACKEND_ROOT) {
  throw new Error('BASE_URL, JWT_SECRET and BACKEND_ROOT are required');
}

const token = jwt.sign({ sub: 'synthetic-proto-user', email: 'synthetic@example.test' }, process.env.JWT_SECRET);
const auth = { Authorization: `Bearer ${token}` };

async function request(path, options = {}) {
  const response = await fetch(base + path, options);
  let body = null;
  try {
    body = await response.json();
  } catch {
    body = null;
  }
  return { status: response.status, body };
}

(async () => {
  const health = await request('/health');
  assert.equal(health.status, 200);
  assert.equal(health.body?.status, 'ok');

  const anonymous = await request('/users/me');
  assert.equal(anonymous.status, 401);

  const updated = await request('/users/me', {
    method: 'PATCH',
    headers: { ...auth, 'Content-Type': 'application/json' },
    body: JSON.stringify({ firstName: 'Proto', heightCm: 181, weightKg: 77 }),
  });
  assert.equal(updated.status, 200);
  assert.equal(updated.body?.heightCm, 181);
  assert.equal(updated.body?.weightKg, 77);

  const readBack = await request('/users/me', { headers: auth });
  assert.equal(readBack.status, 200);
  assert.equal(readBack.body?.heightCm, 181);
  assert.equal(readBack.body?.weightKg, 77);

  console.log(JSON.stringify({
    status: 'PASS',
    checks: ['health 200', 'anonymous 401', 'authenticated PATCH 200', 'authenticated GET returns 181/77'],
  }));
})().catch((error) => {
  console.error('SMOKE TEST FAILED:', error.message);
  process.exit(1);
});
