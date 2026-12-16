#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const net = require('node:net');
const path = require('node:path');
const { createLogger } = require('./logger');
const { PortalClient, requestDirect } = require('./portal');

function sleep(milliseconds) {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

function parseArguments(argv) {
  const options = {
    configPath: '',
    dataDir: '',
    once: false,
    diagnose: false,
    dryRun: false,
  };
  for (let index = 0; index < argv.length; index += 1) {
    const argument = argv[index];
    if (argument === '--config') {
      options.configPath = argv[++index];
    } else if (argument === '--data-dir') {
      options.dataDir = argv[++index];
    } else if (argument === '--once') {
      options.once = true;
    } else if (argument === '--diagnose') {
      options.diagnose = true;
    } else if (argument === '--dry-run') {
      options.dryRun = true;
    } else {
      throw new Error(`Unknown argument: ${argument}`);
    }
  }
  if (!options.configPath || !options.dataDir) {
    throw new Error('--config and --data-dir are required');
  }
  return options;
}

async function readStdinJson() {
  let value = '';
  process.stdin.setEncoding('utf8');
  for await (const chunk of process.stdin) {
    value += chunk;
    if (value.length > 64 * 1024) {
      throw new Error('Credential input is unexpectedly large');
    }
  }
  const credentials = JSON.parse(value || '{}');
  if (!credentials.username || !credentials.password) {
    throw new Error('Credential input must contain username and password');
  }
  return credentials;
}

function validateConfig(config) {
  if (!config.portal || !config.portal.address) {
    throw new Error('config.portal.address is required');
  }
  if (!Array.isArray(config.portal.baseUrls) || config.portal.baseUrls.length === 0) {
    throw new Error('config.portal.baseUrls must contain at least one URL');
  }
  if (config.portal.adapter !== 'srun') {
    throw new Error('config.portal.adapter must be "srun"');
  }
  if (net.isIP(config.portal.address) !== 4) {
    throw new Error('config.portal.address must be an IPv4 address');
  }
  const booleanOptions = [
    ['portal.ignoreTlsErrors', config.portal.ignoreTlsErrors],
    ['portal.allowInsecureHttp', config.portal.allowInsecureHttp],
    [
      'monitor.fallbackReloginWhenQuotaUnknown',
      config.monitor && config.monitor.fallbackReloginWhenQuotaUnknown,
    ],
  ];
  for (const [name, value] of booleanOptions) {
    if (value !== undefined && typeof value !== 'boolean') {
      throw new Error(`${name} must be true or false`);
    }
  }
  for (const value of config.portal.baseUrls) {
    const url = new URL(value);
    if (!['http:', 'https:'].includes(url.protocol)) {
      throw new Error('Portal URLs must use HTTP or HTTPS');
    }
    if (url.protocol === 'http:' && config.portal.allowInsecureHttp !== true) {
      throw new Error('HTTP portal URLs require portal.allowInsecureHttp=true');
    }
  }
  if (!Array.isArray(config.probes) || config.probes.length < 2) {
    throw new Error('At least two independent connectivity probes are required');
  }
  for (const probe of config.probes) {
    if (!probe.name || !probe.url || !probe.address) {
      throw new Error('Each probe requires name, url, and address');
    }
    if (typeof probe.required !== 'boolean') {
      throw new Error(`Probe ${probe.name} required must be true or false`);
    }
    if (net.isIP(probe.address) !== 4) {
      throw new Error(`Probe ${probe.name} address must be IPv4`);
    }
    const probeUrl = new URL(probe.url);
    if (!probe.expectedText && !probe.expectedPattern) {
      throw new Error(`Probe ${probe.name} requires expectedText or expectedPattern`);
    }
    if (probe.expectedPattern) {
      new RegExp(probe.expectedPattern, 'm');
    }
    if (probe.required === true && probeUrl.protocol !== 'https:') {
      throw new Error(`Required probe ${probe.name} must use HTTPS`);
    }
  }
  const requiredProbeAddresses = new Set(
    config.probes.filter((probe) => probe.required === true).map((probe) => probe.address),
  );
  if (requiredProbeAddresses.size < 2) {
    throw new Error('At least two independent connectivity probes must have required=true');
  }
  const monitor = config.monitor || {};
  const ranges = [
    ['portal.requestTimeoutSeconds', config.portal.requestTimeoutSeconds, 2, 60],
    ['monitor.intervalSeconds', monitor.intervalSeconds, 15, 3600],
    ['monitor.failureThreshold', monitor.failureThreshold, 2, 20],
    ['monitor.cooldownMinutes', monitor.cooldownMinutes, 5, 1440],
    ['monitor.maxActionsPerHour', monitor.maxActionsPerHour, 1, 10],
    ['monitor.postLoginDelaySeconds', monitor.postLoginDelaySeconds, 0, 300],
  ];
  for (const [name, value, minimum, maximum] of ranges) {
    if (!Number.isInteger(value) || value < minimum || value > maximum) {
      throw new Error(`${name} must be an integer from ${minimum} to ${maximum}`);
    }
  }
  if (config.logging) {
    if (
      !Number.isInteger(config.logging.maxBytes) ||
      config.logging.maxBytes < 65536 ||
      config.logging.maxBytes > 100 * 1024 * 1024
    ) {
      throw new Error('logging.maxBytes must be an integer from 65536 to 104857600');
    }
    if (
      !Number.isInteger(config.logging.keepFiles) ||
      config.logging.keepFiles < 1 ||
      config.logging.keepFiles > 10
    ) {
      throw new Error('logging.keepFiles must be an integer from 1 to 10');
    }
  }
}

function identitiesMatch(expected, actual) {
  return String(expected).trim().toLowerCase() === String(actual).trim().toLowerCase();
}

function loadState(statePath) {
  try {
    const state = JSON.parse(fs.readFileSync(statePath, 'utf8'));
    return {
      consecutiveFailures: Number(state.consecutiveFailures) || 0,
      actions: Array.isArray(state.actions) ? state.actions : [],
      lastActionAt: state.lastActionAt || null,
      failedActions: Number(state.failedActions) || 0,
      backoffUntil: state.backoffUntil || null,
      needsLogin: Boolean(state.needsLogin),
    };
  } catch (error) {
    if (error.code !== 'ENOENT' && !(error instanceof SyntaxError)) {
      throw error;
    }
    return {
      consecutiveFailures: 0,
      actions: [],
      lastActionAt: null,
      failedActions: 0,
      backoffUntil: null,
      needsLogin: false,
    };
  }
}

function saveState(statePath, state) {
  fs.mkdirSync(path.dirname(statePath), { recursive: true });
  const temporaryPath = `${statePath}.${process.pid}.tmp`;
  fs.writeFileSync(temporaryPath, `${JSON.stringify(state, null, 2)}\n`, {
    encoding: 'utf8',
    mode: 0o600,
  });
  fs.renameSync(temporaryPath, statePath);
}

function acquireLock(lockPath) {
  fs.mkdirSync(path.dirname(lockPath), { recursive: true });
  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      const handle = fs.openSync(lockPath, 'wx', 0o600);
      fs.writeFileSync(handle, String(process.pid), 'utf8');
      fs.closeSync(handle);
      return () => {
        try {
          if (fs.readFileSync(lockPath, 'utf8').trim() === String(process.pid)) {
            fs.unlinkSync(lockPath);
          }
        } catch {
          // Process shutdown should not be blocked by lock cleanup.
        }
      };
    } catch (error) {
      if (error.code !== 'EEXIST') {
        throw error;
      }
      const oldPid = Number(fs.readFileSync(lockPath, 'utf8').trim());
      try {
        process.kill(oldPid, 0);
        throw new Error(`Another watchdog instance is already running (PID ${oldPid})`);
      } catch (processError) {
        if (processError.message.startsWith('Another watchdog')) {
          throw processError;
        }
        fs.unlinkSync(lockPath);
      }
    }
  }
  throw new Error('Could not acquire the watchdog lock');
}

async function runProbe(probe, timeoutMs) {
  const startedAt = Date.now();
  try {
    const response = await requestDirect(probe.url, {
      address: probe.address,
      timeoutMs,
      ignoreTlsErrors: false,
      followRedirects: 0,
      maxBodyBytes: 256 * 1024,
    });
    const statusOk = response.statusCode >= 200 && response.statusCode < 300;
    const textOk = probe.expectedText
      ? response.body.trim() === probe.expectedText
      : true;
    const patternOk = probe.expectedPattern
      ? new RegExp(probe.expectedPattern, 'm').test(response.body)
      : true;
    return {
      name: probe.name,
      required: probe.required === true,
      ok: statusOk && textOk && patternOk,
      statusCode: response.statusCode,
      durationMs: Date.now() - startedAt,
    };
  } catch (error) {
    return {
      name: probe.name,
      required: probe.required === true,
      ok: false,
      error: error.message,
      durationMs: Date.now() - startedAt,
    };
  }
}

function connectivityHealthy(probes) {
  const required = probes.filter((probe) => probe.required);
  return required.length > 0 ? required.some((probe) => probe.ok) : probes.some((probe) => probe.ok);
}

function decideAction({ failureCount, monitor, portalStatus }) {
  if (failureCount < monitor.failureThreshold) {
    return { action: 'none', reason: 'failure-threshold-not-reached' };
  }
  if (!portalStatus || portalStatus.reachable === false) {
    return { action: 'none', reason: 'portal-unreachable' };
  }
  if (portalStatus.state === 'offline') {
    return { action: 'login', reason: 'portal-session-offline' };
  }
  if (portalStatus.state !== 'online') {
    return { action: 'none', reason: 'portal-state-unknown' };
  }
  if (portalStatus.quota && portalStatus.quota.exhausted) {
    return { action: 'relogin', reason: 'portal-reports-quota-exhausted' };
  }
  if (portalStatus.quota && portalStatus.quota.known) {
    return { action: 'none', reason: 'portal-reports-usable-quota' };
  }
  if (monitor.fallbackReloginWhenQuotaUnknown === true) {
    return { action: 'relogin', reason: 'strict-offline-fallback' };
  }
  return { action: 'none', reason: 'quota-unknown-and-fallback-disabled' };
}

function rateLimitReason(state, monitor, now = Date.now(), recoveryMode = false) {
  const oneHourAgo = now - 60 * 60 * 1000;
  state.actions = state.actions.filter((value) => Date.parse(value) >= oneHourAgo);
  if (!recoveryMode && state.actions.length >= monitor.maxActionsPerHour) {
    return 'hourly-action-limit';
  }
  if (!recoveryMode && state.lastActionAt) {
    const nextAllowed = Date.parse(state.lastActionAt) + monitor.cooldownMinutes * 60 * 1000;
    if (now < nextAllowed) {
      return 'cooldown';
    }
  }
  if (state.backoffUntil && now < Date.parse(state.backoffUntil)) {
    return 'failure-backoff';
  }
  return null;
}

function recordAction(state, succeeded, now = Date.now()) {
  const timestamp = new Date(now).toISOString();
  state.lastActionAt = timestamp;
  state.actions.push(timestamp);
  if (succeeded) {
    state.failedActions = 0;
    state.backoffUntil = null;
  } else {
    state.failedActions += 1;
    const delayMinutes = Math.min(60, 2 ** Math.min(state.failedActions, 5));
    state.backoffUntil = new Date(now + delayMinutes * 60 * 1000).toISOString();
  }
}

class Watchdog {
  constructor({ config, credentials, dataDir, dryRun, logger, portal, sleeper = sleep }) {
    this.config = config;
    this.credentials = credentials;
    this.dataDir = dataDir;
    this.dryRun = dryRun;
    this.logger = logger;
    this.portal = portal || new PortalClient(config.portal);
    this.sleeper = sleeper;
    this.statePath = path.join(dataDir, 'state.json');
    this.state = loadState(this.statePath);
  }

  persist() {
    saveState(this.statePath, this.state);
  }

  async probes() {
    const timeoutMs = Math.max(3000, (this.config.portal.requestTimeoutSeconds || 8) * 1000);
    return Promise.all(this.config.probes.map((probe) => runProbe(probe, timeoutMs)));
  }

  async diagnose() {
    const probes = await this.probes();
    let discovery;
    let portalStatus;
    let challenge = { ok: false };
    try {
      discovery = await this.portal.discover();
      portalStatus = await this.portal.status();
      challenge = await this.portal.challenge(this.credentials.username);
    } catch (error) {
      if (!portalStatus) {
        portalStatus = { reachable: false, error: error.message };
      }
      challenge = { ok: false, error: error.message };
    }
    return {
      ok:
        Boolean(discovery) &&
        Boolean(portalStatus && portalStatus.reachable) &&
        ['online', 'offline'].includes(portalStatus.state) &&
        challenge.ok &&
        challenge.clientIpPresent,
      probes,
      portal: {
        discovery,
        status: portalStatus,
        challenge,
      },
      safeguards: {
        failureThreshold: this.config.monitor.failureThreshold,
        cooldownMinutes: this.config.monitor.cooldownMinutes,
        maxActionsPerHour: this.config.monitor.maxActionsPerHour,
        fallbackReloginWhenQuotaUnknown:
          this.config.monitor.fallbackReloginWhenQuotaUnknown,
      },
    };
  }

  async waitForPortalState(expectedState, attempts = 10) {
    let status;
    for (let attempt = 0; attempt < attempts; attempt += 1) {
      status = await this.portal.status();
      if (status.state === expectedState) {
        return status;
      }
      await this.sleeper(1000);
    }
    throw new Error(`Portal did not enter ${expectedState} state`);
  }

  async performAction(decision, portalStatus) {
    if (this.dryRun) {
      this.logger.warn('Dry run. Skipped the planned sign-in or sign-out.', decision);
      return { attempted: false, succeeded: false, dryRun: true };
    }

    let succeeded = false;
    try {
      if (decision.action === 'relogin') {
        this.logger.warn('Signing out before reconnecting to the campus portal', {
          reason: decision.reason,
        });
        await this.portal.logout(this.credentials, portalStatus);
        this.state.needsLogin = true;
        this.persist();
        await this.waitForPortalState('offline');
      }

      this.logger.warn('Logging in to the campus portal', { reason: decision.reason });
      await this.portal.login(this.credentials);
      await this.waitForPortalState('online');
      this.state.needsLogin = false;
      this.persist();
      await this.sleeper(this.config.monitor.postLoginDelaySeconds * 1000);
      const probes = await this.probes();
      succeeded = connectivityHealthy(probes);
      this.logger[succeeded ? 'info' : 'warn']('Checked internet access after signing in', {
        restored: succeeded,
        probes,
      });
      return { attempted: true, succeeded, probes };
    } finally {
      recordAction(this.state, succeeded);
      this.persist();
    }
  }

  async runCycle() {
    const probes = await this.probes();
    if (connectivityHealthy(probes)) {
      if (this.state.consecutiveFailures > 0) {
        this.logger.info('Internet connectivity recovered', { probes });
      }
      this.state.consecutiveFailures = 0;
      this.state.needsLogin = false;
      this.persist();
      return { state: 'healthy', probes };
    }

    this.state.consecutiveFailures += 1;
    this.persist();
    this.logger.warn('None of the required probes reached the internet', {
      consecutiveFailures: this.state.consecutiveFailures,
      probes,
    });

    if (this.state.consecutiveFailures < this.config.monitor.failureThreshold) {
      return { state: 'waiting-threshold', probes };
    }

    let portalStatus;
    try {
      portalStatus = await this.portal.status();
    } catch (error) {
      this.logger.warn('Could not reach the portal. Skipping this check.', {
        error: error.message,
      });
      return { state: 'portal-unreachable', probes, error: error.message };
    }

    if (portalStatus.state === 'online') {
      if (!portalStatus.username) {
        this.logger.error('Could not identify the signed-in account. Leaving the session unchanged.');
        return { state: 'account-unverified', probes, portalStatus };
      }
      if (!identitiesMatch(this.credentials.username, portalStatus.username)) {
        this.logger.error('Another account is signed in. Leaving its session unchanged.');
        return { state: 'account-mismatch', probes, portalStatus };
      }
      if (this.state.needsLogin) {
        this.state.needsLogin = false;
        this.persist();
      }
    }

    const decision = decideAction({
      failureCount: this.state.consecutiveFailures,
      monitor: this.config.monitor,
      portalStatus,
    });
    if (decision.action === 'none') {
      this.logger.warn('Internet access failed. Keeping the current portal session.', {
        reason: decision.reason,
        portalState: portalStatus.state,
        quotaKnown: Boolean(portalStatus.quota && portalStatus.quota.known),
      });
      return { state: 'no-action', probes, portalStatus, decision };
    }

    const recoveryMode = this.state.needsLogin && decision.action === 'login';
    const limit = rateLimitReason(this.state, this.config.monitor, Date.now(), recoveryMode);
    if (limit) {
      this.logger.warn('Waiting before the next sign-in attempt', { reason: limit });
      return { state: 'rate-limited', probes, portalStatus, decision, limit };
    }

    const result = await this.performAction(decision, portalStatus);
    if (result.succeeded) {
      this.state.consecutiveFailures = 0;
      this.persist();
    }
    return { state: result.dryRun ? 'dry-run' : 'action-finished', decision, result };
  }
}

async function main() {
  const options = parseArguments(process.argv.slice(2));
  const config = JSON.parse(fs.readFileSync(options.configPath, 'utf8'));
  validateConfig(config);
  const credentialsPromise = readStdinJson();
  fs.mkdirSync(options.dataDir, { recursive: true });
  const logger = createLogger({
    logPath: path.join(options.dataDir, 'watchdog.log'),
    maxBytes: config.logging && config.logging.maxBytes,
    keepFiles: config.logging && config.logging.keepFiles,
    consoleOutput: options.once || options.diagnose || options.dryRun,
  });
  const credentials = await credentialsPromise;
  const watchdog = new Watchdog({
    config,
    credentials,
    dataDir: options.dataDir,
    dryRun: options.dryRun,
    logger,
  });

  if (options.diagnose) {
    const diagnosis = await watchdog.diagnose();
    process.stdout.write(`${JSON.stringify(diagnosis, null, 2)}\n`);
    if (!diagnosis.ok) {
      process.exitCode = 2;
    }
    return;
  }

  const releaseLock = acquireLock(path.join(options.dataDir, 'watchdog.lock'));
  const cleanup = () => {
    releaseLock();
    process.exit(0);
  };
  process.once('SIGINT', cleanup);
  process.once('SIGTERM', cleanup);

  try {
    if (options.once) {
      await watchdog.runCycle();
      return;
    }

    logger.info('Campus watchdog started', {
      intervalSeconds: config.monitor.intervalSeconds,
      dryRun: options.dryRun,
    });
    while (true) {
      try {
        await watchdog.runCycle();
      } catch (error) {
        logger.error('Watchdog cycle failed', { error: error.message });
      }
      await sleep(config.monitor.intervalSeconds * 1000);
    }
  } finally {
    releaseLock();
  }
}

if (require.main === module) {
  main().catch((error) => {
    process.stderr.write(`NCUT watchdog: ${error.message}\n`);
    process.exitCode = 1;
  });
}

module.exports = {
  Watchdog,
  connectivityHealthy,
  decideAction,
  identitiesMatch,
  loadState,
  parseArguments,
  rateLimitReason,
  recordAction,
  runProbe,
  saveState,
  validateConfig,
};
