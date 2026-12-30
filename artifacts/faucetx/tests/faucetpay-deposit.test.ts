import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { resolveApiOrigin, resolveApiUrl } from '../src/lib/apiBase.ts';

const screenSource = await readFile(
  new URL('../src/screens/FaucetPayDepositScreen.tsx', import.meta.url),
  'utf8',
);

test('configured absolute API URLs resolve to their trusted origin', () => {
  const apiPath = resolveApiUrl('/', 'https://api.faucetx.example/');

  assert.equal(apiPath, 'https://api.faucetx.example/');
  assert.equal(
    resolveApiOrigin(apiPath, 'https://miniapp.faucetx.example'),
    'https://api.faucetx.example',
  );
});

test('unset API base resolves the relative API path against the current page origin', () => {
  const apiPath = resolveApiUrl('/');

  assert.equal(apiPath, '/');
  assert.equal(
    resolveApiOrigin(apiPath, 'https://miniapp.faucetx.example'),
    'https://miniapp.faucetx.example',
  );
});

test('checkout still requires HTTPS, the trusted API origin, exact handoff path, and a 64-digit hex token', () => {
  assert.ok(screenSource.includes("url.protocol !== 'https:'"));
  assert.ok(
    screenSource.includes(
      "url.origin !== resolveApiOrigin(apiUrl('/'), window.location.origin)",
    ),
  );
  assert.ok(
    screenSource.includes(
      "url.pathname !== '/api/ad-deposit/faucetpay/checkout/handoff'",
    ),
  );
  assert.ok(
    screenSource.includes("!/^[0-9a-f]{64}$/.test(url.searchParams.get('token') ?? '')"),
  );
});
