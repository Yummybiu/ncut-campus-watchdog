'use strict';

const http = require('node:http');
const https = require('node:https');
const net = require('node:net');
const { URL } = require('node:url');
const { buildLoginParameters } = require('./srun');

const EXHAUSTED_PATTERN = /(?:flowover|(?:flow|traffic)[^\n]{0,30}(?:exceed(?:ed)?|exhausted|limit\s*(?:reached|exceeded)|used\s*up|0\s*(?:b|bytes?)\s*(?:left|remain))|\u6d41\u91cf[^\n]{0,20}(?:\u7528\u5c3d|\u8017\u5c3d|\u8d85\u51fa|\u5df2\u7528\u5b8c)|\u5269\u4f59\u6d41\u91cf[^\n]{0,10}(?:0(?:\.0+)?\s*(?:b|kb|mb|gb|tb)?)(?:\D|$))/i;

function requestDirect(target, options = {}) {
  const {
    address,
    body,
    headers = {},
    method = 'GET',
    timeoutMs = 8000,
    ignoreTlsErrors = false,
    followRedirects = 3,
    maxBodyBytes = 1024 * 1024,
  } = options;
  const url = target instanceof URL ? target : new URL(target);
  const transport = url.protocol === 'https:' ? https : http;

  return new Promise((resolve, reject) => {
    const requestOptions = {
      protocol: url.protocol,
      hostname: url.hostname,
      port: url.port || undefined,
      path: `${url.pathname}${url.search}`,
      method,
      headers: {
        'User-Agent': 'NCUT-Campus-Watchdog/0.1',
        Accept: '*/*',
        ...headers,
      },
      lookup: address
        ? (_hostname, lookupOptions, callback) => {
            if (lookupOptions && lookupOptions.all) {
              callback(null, [{ address, family: 4 }]);
            } else {
              callback(null, address, 4);
            }
          }
        : undefined,
      servername: net.isIP(url.hostname) ? undefined : url.hostname,
      rejectUnauthorized: !ignoreTlsErrors,
    };

    const request = transport.request(requestOptions, (response) => {
      const chunks = [];
      let length = 0;
      response.on('data', (chunk) => {
        length += chunk.length;
        if (length > maxBodyBytes) {
          request.destroy(new Error(`Response exceeded ${maxBodyBytes} bytes`));
          return;
        }
        chunks.push(chunk);
      });
      response.on('end', async () => {
        const responseBody = Buffer.concat(chunks).toString('utf8');
        const location = response.headers.location;
        const redirect = location ? new URL(location, url) : null;
        if (
          redirect &&
          redirect.origin === url.origin &&
          followRedirects > 0 &&
          [301, 302, 303, 307, 308].includes(response.statusCode)
        ) {
          try {
            const redirectAsGet =
              response.statusCode === 303 ||
              ([301, 302].includes(response.statusCode) && method === 'POST');
            const redirectHeaders = { ...headers };
            if (redirectAsGet) {
              delete redirectHeaders['Content-Type'];
              delete redirectHeaders['Content-Length'];
              delete redirectHeaders['content-type'];
              delete redirectHeaders['content-length'];
            }
            const redirected = await requestDirect(redirect, {
              ...options,
              address,
              body: redirectAsGet ? undefined : body,
              headers: redirectHeaders,
              method: redirectAsGet ? 'GET' : method,
              followRedirects: followRedirects - 1,
            });
            resolve(redirected);
          } catch (error) {
            reject(error);
          }
          return;
        }

        resolve({
          statusCode: response.statusCode,
          headers: response.headers,
          body: responseBody,
          url: url.toString(),
        });
      });
    });

    request.setTimeout(timeoutMs, () => {
      request.destroy(new Error(`Request timed out after ${timeoutMs} ms`));
    });
    request.on('error', reject);
    if (body !== undefined) {
      request.write(body);
    }
    request.end();
  });
}

function parseJsonp(value) {
  const trimmed = value.trim();
  if (!trimmed) {
    throw new Error('Portal returned an empty response');
  }
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    return JSON.parse(trimmed);
  }
  const match = trimmed.match(/^[^(]*\(([\s\S]*)\)\s*;?\s*$/);
  if (!match) {
    throw new Error('Portal response was not JSON or JSONP');
  }
  return JSON.parse(match[1]);
}

function normalizedPortalError(data) {
  return String(
    data.error_msg ||
      data.error ||
      data.res ||
      data.message ||
      data.suc_msg ||
      '',
  ).trim();
}

function quotaFrom(data) {
  if (EXHAUSTED_PATTERN.test(normalizedPortalError(data))) {
    return { known: true, exhausted: true, source: 'portal-error' };
  }
  const remainingKeys = [
    'remain_bytes',
    'remaining_bytes',
    'remain_flow',
    'remaining_flow',
    'flow_balance',
    'traffic_balance',
    'remain_flux',
  ];
  for (const key of remainingKeys) {
    if (Object.prototype.hasOwnProperty.call(data, key)) {
      const value = Number(data[key]);
      if (Number.isFinite(value)) {
        if (value === 0) {
          return { known: false, exhausted: false, source: `${key}-zero-ambiguous`, remaining: 0 };
        }
        return { known: true, exhausted: false, source: key, remaining: value };
      }
    }
  }

  return { known: false, exhausted: false, source: 'unknown' };
}

function timestampCallback() {
  const now = Date.now();
  return { now, callback: `jQuery${now}_${now}` };
}

function appendQuery(baseUrl, path, parameters) {
  const url = new URL(path, baseUrl);
  for (const [key, value] of Object.entries(parameters)) {
    if (value !== undefined && value !== null) {
      url.searchParams.set(key, String(value));
    }
  }
  return url;
}

class SrunPortal {
  constructor(config, baseUrl) {
    this.config = config;
    this.baseUrl = baseUrl;
    this.timeoutMs = (config.requestTimeoutSeconds || 8) * 1000;
  }

  async request(path, parameters = {}) {
    const url = appendQuery(this.baseUrl, path, parameters);
    return requestDirect(url, {
      address: this.config.address,
      timeoutMs: this.timeoutMs,
      ignoreTlsErrors: this.config.ignoreTlsErrors === true,
    });
  }

  async rawStatus() {
    const { now, callback } = timestampCallback();
    const response = await this.request('/cgi-bin/rad_user_info', {
      callback,
      _: now,
    });
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw new Error(`Portal status returned HTTP ${response.statusCode}`);
    }
    return parseJsonp(response.body);
  }

  ensureHttpSuccess(response, operation) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw new Error(`${operation} returned HTTP ${response.statusCode}`);
    }
  }

  async status() {
    const data = await this.rawStatus();
    const error = normalizedPortalError(data).toLowerCase();
    const offline = /not_online|not online|user_not_online|offline/.test(error);
    const online = !offline && (error === 'ok' || Boolean(data.user_name));
    if (!online && !offline) {
      return {
        reachable: true,
        state: 'unknown',
        reason: normalizedPortalError(data) || 'Unrecognized Srun status response',
        rawKeys: Object.keys(data),
      };
    }

    const quota = quotaFrom(data);
    return {
      reachable: true,
      state: online ? 'online' : 'offline',
      username: data.user_name || '',
      ip: data.online_ip || data.client_ip || '',
      quota,
      rawKeys: Object.keys(data),
    };
  }

  async challenge(username, ip = '') {
    const { now, callback } = timestampCallback();
    const response = await this.request('/cgi-bin/get_challenge', {
      callback,
      username,
      ip,
      _: now,
    });
    this.ensureHttpSuccess(response, 'Portal challenge');
    const data = parseJsonp(response.body);
    if (!data.challenge) {
      throw new Error(`Portal challenge failed: ${normalizedPortalError(data) || 'missing challenge'}`);
    }
    return { token: data.challenge, ip: data.client_ip || data.online_ip || ip };
  }

  async login(credentials) {
    const challenge = await this.challenge(credentials.username);
    if (!challenge.ip) {
      throw new Error('Portal challenge did not return the client IP');
    }
    const parameters = buildLoginParameters({
      username: credentials.username,
      password: credentials.password,
      ip: challenge.ip,
      acId: this.config.acId || '1',
      token: challenge.token,
      n: this.config.n || '200',
      type: this.config.type || '1',
      encVer: this.config.encVer || 'srun_bx1',
    });
    const { now, callback } = timestampCallback();
    const response = await this.request('/cgi-bin/srun_portal', {
      callback,
      ...parameters,
      _: now,
    });
    this.ensureHttpSuccess(response, 'Portal login');
    const data = parseJsonp(response.body);
    const result = normalizedPortalError(data).toLowerCase();
    const ok =
      data.access_token ||
      String(data.ecode || '').toUpperCase() === 'E0000' ||
      ['ok', 'suc'].includes(String(data.error || data.res || '').toLowerCase()) ||
      /login_ok|login success|\u767b\u5f55\u6210\u529f/.test(result);
    if (!ok) {
      throw new Error(`Portal login failed: ${normalizedPortalError(data) || 'unknown response'}`);
    }
    return { ok: true };
  }

  async logout(credentials, currentStatus = {}) {
    const ip = currentStatus.ip || '';
    const { now, callback } = timestampCallback();
    const response = await this.request('/cgi-bin/srun_portal', {
      callback,
      action: 'logout',
      username: credentials.username,
      ac_id: this.config.acId || '1',
      ip,
      _: now,
    });
    this.ensureHttpSuccess(response, 'Portal logout');
    const data = parseJsonp(response.body);
    const result = normalizedPortalError(data).toLowerCase();
    const ok =
      String(data.ecode || '').toUpperCase() === 'E0000' ||
      ['ok', 'suc'].includes(String(data.error || data.res || '').toLowerCase()) ||
      /logout_ok|logout success|\u9000\u51fa\u6210\u529f|not_online/.test(result);
    if (!ok) {
      throw new Error(`Portal logout failed: ${normalizedPortalError(data) || 'unknown response'}`);
    }
    return { ok: true };
  }
}

class PortalClient {
  constructor(config) {
    this.config = config;
    this.adapter = null;
    this.discovery = null;
  }

  async discover() {
    const errors = [];
    const baseUrls = this.config.baseUrls || [this.config.baseUrl];
    for (const baseUrl of baseUrls.filter(Boolean)) {
      if (new URL(baseUrl).protocol === 'http:' && this.config.allowInsecureHttp !== true) {
        errors.push(`${baseUrl}: insecure HTTP is disabled`);
        continue;
      }
      const srun = new SrunPortal(this.config, baseUrl);
      try {
        const data = await srun.rawStatus();
        const keys = Object.keys(data);
        if (
          keys.some((key) =>
            ['error', 'error_msg', 'user_name', 'online_ip', 'client_ip', 'res'].includes(key),
          )
        ) {
          this.adapter = srun;
          this.discovery = {
            adapter: 'srun',
            baseUrl,
            statusKeys: keys,
            parameters: {
              acId: this.config.acId || '1',
              n: this.config.n || '200',
              type: this.config.type || '1',
              encVer: this.config.encVer || 'srun_bx1',
            },
          };
          return this.discovery;
        }
      } catch (error) {
        errors.push(`${baseUrl} Srun probe: ${error.message}`);
      }
    }
    throw new Error(`Portal protocol discovery failed. ${errors.join(' | ')}`);
  }

  async ensureAdapter() {
    if (!this.adapter) {
      await this.discover();
    }
    return this.adapter;
  }

  async status() {
    const adapter = await this.ensureAdapter();
    return adapter.status();
  }

  async challenge(username) {
    const adapter = await this.ensureAdapter();
    const result = await adapter.challenge(username);
    return { ok: true, clientIpPresent: Boolean(result.ip) };
  }

  async login(credentials) {
    const adapter = await this.ensureAdapter();
    return adapter.login(credentials);
  }

  async logout(credentials, status) {
    const adapter = await this.ensureAdapter();
    return adapter.logout(credentials, status);
  }
}

module.exports = {
  PortalClient,
  SrunPortal,
  parseJsonp,
  quotaFrom,
  requestDirect,
};
