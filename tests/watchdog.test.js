'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const {
  Watchdog,
  connectivityHealthy,
  decideAction,
  identitiesMatch,
  rateLimitReason,
  validateConfig,
} = require('../src/watchdog');

const monitor = {
  intervalSeconds: 30,
  failureThreshold: 3,
  cooldownMinutes: 15,
  maxActionsPerHour: 3,
  postLoginDelaySeconds: 0,
  fallbackReloginWhenQuotaUnknown: false,
};

const config = {
  portal: {
    baseUrls: ['https://portal.test'],
    address: '10.0.0.250',
    adapter: 'srun',
    requestTimeoutSeconds: 2,
  },
  probes: [
    { name: 'one', url: 'https://one.test', address: '192.0.2.1', expectedText: 'one', required: true },
    { name: 'two', url: 'https://two.test', address: '192.0.2.2', expectedText: 'two', required: true },
  ],
  monitor,
};

const logger = {
  debug() {},
  info() {},
  warn() {},
  error() {},
};

test('decision table fails closed unless the portal is offline or quota is exhausted', () => {
  assert.equal(
    decideAction({ failureCount: 2, monitor, portalStatus: { state: 'offline' } }).action,
    'none',
  );
  assert.equal(
    decideAction({ failureCount: 3, monitor, portalStatus: { reachable: true, state: 'offline' } })
      .action,
    'login',
  );
  assert.equal(
    decideAction({
      failureCount: 3,
      monitor,
      portalStatus: { reachable: true, state: 'online', quota: { known: true, exhausted: true } },
    }).action,
    'relogin',
  );
  assert.equal(
    decideAction({
      failureCount: 3,
      monitor: { ...monitor, fallbackReloginWhenQuotaUnknown: 'true' },
      portalStatus: { reachable: true, state: 'online', quota: { known: false } },
    }).action,
    'none',
  );
  assert.equal(
    decideAction({
      failureCount: 3,
      monitor,
      portalStatus: { reachable: true, state: 'online', quota: { known: true, exhausted: false } },
    }).action,
    'none',
  );
  assert.equal(
    decideAction({
      failureCount: 3,
      monitor,
      portalStatus: { reachable: true, state: 'online', quota: { known: false } },
    }).action,
    'none',
  );
  assert.equal(
    decideAction({
      failureCount: 3,
      monitor: { ...monitor, fallbackReloginWhenQuotaUnknown: true },
      portalStatus: { reachable: true, state: 'online', quota: { known: false } },
    }).action,
    'relogin',
  );
});

test('login recovery bypasses cooldown and hourly limits but still honors failure backoff', () => {
  const now = Date.now();
  const state = {
    actions: [new Date(now - 1000).toISOString(), new Date(now - 2000).toISOString(), new Date(now - 3000).toISOString()],
    lastActionAt: new Date(now - 1000).toISOString(),
    backoffUntil: null,
  };
  assert.equal(rateLimitReason(state, monitor, now, false), 'hourly-action-limit');
  assert.equal(rateLimitReason(state, monitor, now, true), null);
  state.backoffUntil = new Date(now + 60_000).toISOString();
  assert.equal(rateLimitReason(state, monitor, now, true), 'failure-backoff');
});

test('online account matching is exact and case-insensitive', () => {
  assert.equal(identitiesMatch('Student01', 'student01'), true);
  assert.equal(identitiesMatch('student01@ncut', 'student01'), false);
  assert.equal(identitiesMatch('student01', 'other01'), false);
});

test('optional probes are ignored and either independent required probe can prove connectivity', () => {
  assert.equal(
    connectivityHealthy([
      { name: 'NCSI', required: false, ok: true },
      { name: 'Cloudflare', required: true, ok: false },
      { name: 'AliDNS', required: true, ok: false },
    ]),
    false,
  );
  assert.equal(
    connectivityHealthy([
      { name: 'NCSI', required: false, ok: false },
      { name: 'Cloudflare', required: true, ok: true },
      { name: 'AliDNS', required: true, ok: false },
    ]),
    true,
  );
});

test('an exhausted online session performs one logout/login and verifies connectivity', async (context) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'ncut-watchdog-'));
  context.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const calls = [];
  const statuses = [
    { reachable: true, state: 'online', username: 'u', ip: '10.5.91.121', quota: { known: true, exhausted: true } },
    { reachable: true, state: 'offline', quota: { known: false } },
    { reachable: true, state: 'online', ip: '10.5.91.121', quota: { known: true, exhausted: false } },
  ];
  const portal = {
    async status() {
      return statuses.shift();
    },
    async logout() {
      calls.push('logout');
    },
    async login() {
      calls.push('login');
    },
  };
  const watchdog = new Watchdog({
    config,
    credentials: { username: 'u', password: 'p' },
    dataDir: directory,
    dryRun: false,
    logger,
    portal,
    sleeper: async () => {},
  });
  watchdog.state.consecutiveFailures = 2;
  const probeResults = [
    [
      { name: 'one', ok: false, required: true },
      { name: 'two', ok: false, required: true },
    ],
    [
      { name: 'one', ok: true, required: true },
      { name: 'two', ok: false, required: true },
    ],
  ];
  watchdog.probes = async () => probeResults.shift();
  const result = await watchdog.runCycle();
  assert.deepEqual(calls, ['logout', 'login']);
  assert.equal(result.result.succeeded, true);
  assert.equal(watchdog.state.consecutiveFailures, 0);
  assert.equal(watchdog.state.needsLogin, false);
});

test('diagnosis requires both Srun status and a read-only challenge', async (context) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'ncut-watchdog-'));
  context.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const portal = {
    async discover() {
      return { adapter: 'srun' };
    },
    async status() {
      return { reachable: true, state: 'online', username: 'u', quota: { known: false } };
    },
    async challenge(username) {
      assert.equal(username, 'u');
      return { ok: true, clientIpPresent: true };
    },
  };
  const watchdog = new Watchdog({
    config,
    credentials: { username: 'u', password: 'p' },
    dataDir: directory,
    dryRun: false,
    logger,
    portal,
  });
  watchdog.probes = async () => [
    { name: 'one', required: true, ok: true },
    { name: 'two', required: true, ok: true },
  ];
  const diagnosis = await watchdog.diagnose();
  assert.equal(diagnosis.ok, true);
  assert.deepEqual(diagnosis.portal.challenge, { ok: true, clientIpPresent: true });

  portal.challenge = async () => ({ ok: true, clientIpPresent: false });
  const missingIpDiagnosis = await watchdog.diagnose();
  assert.equal(missingIpDiagnosis.ok, false);
});

test('an online session with no account identity is never logged out', async (context) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'ncut-watchdog-'));
  context.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  let logoutCalled = false;
  const portal = {
    async status() {
      return { reachable: true, state: 'online', quota: { known: true, exhausted: true } };
    },
    async logout() {
      logoutCalled = true;
    },
  };
  const watchdog = new Watchdog({
    config,
    credentials: { username: 'u', password: 'p' },
    dataDir: directory,
    dryRun: false,
    logger,
    portal,
  });
  watchdog.state.consecutiveFailures = 2;
  watchdog.probes = async () => [
    { name: 'one', ok: false, required: true },
    { name: 'two', ok: false, required: true },
  ];
  const result = await watchdog.runCycle();
  assert.equal(result.state, 'account-unverified');
  assert.equal(logoutCalled, false);
});

test('a failed login after logout persists the recovery phase', async (context) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'ncut-watchdog-'));
  context.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const statuses = [
    { reachable: true, state: 'online', username: 'u', quota: { known: true, exhausted: true } },
    { reachable: true, state: 'offline', quota: { known: false } },
  ];
  const portal = {
    async status() {
      return statuses.shift();
    },
    async logout() {},
    async login() {
      throw new Error('simulated login failure');
    },
  };
  const watchdog = new Watchdog({
    config,
    credentials: { username: 'u', password: 'p' },
    dataDir: directory,
    dryRun: false,
    logger,
    portal,
    sleeper: async () => {},
  });
  watchdog.state.consecutiveFailures = 2;
  watchdog.probes = async () => [
    { name: 'one', ok: false, required: true },
    { name: 'two', ok: false, required: true },
  ];
  await assert.rejects(watchdog.runCycle(), /simulated login failure/);
  assert.equal(watchdog.state.needsLogin, true);
  assert.equal(JSON.parse(fs.readFileSync(path.join(directory, 'state.json'))).needsLogin, true);
});

test('pending login state never lets an online relogin bypass action limits', async (context) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'ncut-watchdog-'));
  context.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  let logoutCalled = false;
  const watchdog = new Watchdog({
    config: {
      ...config,
      monitor: { ...monitor, fallbackReloginWhenQuotaUnknown: true },
    },
    credentials: { username: 'u', password: 'p' },
    dataDir: directory,
    dryRun: false,
    logger,
    portal: {
      async status() {
        return { reachable: true, state: 'online', username: 'u', quota: { known: false } };
      },
      async logout() {
        logoutCalled = true;
      },
    },
  });
  const now = Date.now();
  watchdog.state.consecutiveFailures = 2;
  watchdog.state.needsLogin = true;
  watchdog.state.actions = [
    new Date(now - 1000).toISOString(),
    new Date(now - 2000).toISOString(),
    new Date(now - 3000).toISOString(),
  ];
  watchdog.probes = async () => [
    { name: 'one', ok: false, required: true },
    { name: 'two', ok: false, required: true },
  ];

  const result = await watchdog.runCycle();
  assert.equal(result.state, 'rate-limited');
  assert.equal(result.limit, 'hourly-action-limit');
  assert.equal(logoutCalled, false);
  assert.equal(watchdog.state.needsLogin, false);
});

test('configuration rejects unsafe monitoring thresholds', () => {
  assert.doesNotThrow(() => validateConfig(config));
  assert.throws(
    () => validateConfig({ ...config, monitor: { ...monitor, failureThreshold: 1 } }),
    /failureThreshold/,
  );
  assert.throws(
    () => validateConfig({ ...config, monitor: { ...monitor, cooldownMinutes: 1 } }),
    /cooldownMinutes/,
  );
  assert.throws(
    () =>
      validateConfig({
        ...config,
        portal: { ...config.portal, ignoreTlsErrors: 'false' },
      }),
    /ignoreTlsErrors/,
  );
  assert.throws(
    () =>
      validateConfig({
        ...config,
        monitor: { ...monitor, fallbackReloginWhenQuotaUnknown: 'true' },
      }),
    /fallbackReloginWhenQuotaUnknown/,
  );
  assert.throws(
    () =>
      validateConfig({
        ...config,
        probes: config.probes.map((probe, index) =>
          index === 0 ? { ...probe, required: 'false' } : probe,
        ),
      }),
    /required/,
  );
});
