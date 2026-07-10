'use strict';

const assert = require('node:assert/strict');
const http = require('node:http');
const test = require('node:test');
const {
  PortalClient,
  parseJsonp,
  quotaFrom,
  requestDirect,
} = require('../src/portal');

function listen(server) {
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => resolve(server.address().port));
  });
}

function close(server) {
  return new Promise((resolve, reject) => {
    server.close((error) => (error ? reject(error) : resolve()));
  });
}

test('JSONP and quota responses are parsed conservatively', () => {
  assert.deepEqual(parseJsonp('callback({"error":"ok","user_name":"u"});'), {
    error: 'ok',
    user_name: 'u',
  });
  assert.deepEqual(parseJsonp('{"error":"not_online_error"}'), {
    error: 'not_online_error',
  });
  assert.deepEqual(quotaFrom({ remain_flux: 0 }), {
    known: false,
    exhausted: false,
    source: 'remain_flux-zero-ambiguous',
    remaining: 0,
  });
  assert.equal(quotaFrom({ remain_flux: 1024 }).exhausted, false);
  assert.equal(quotaFrom({ remain_flux: -1 }).exhausted, false);
  assert.equal(quotaFrom({ error_msg: 'Traffic limit reached' }).exhausted, true);
  assert.equal(quotaFrom({ error_msg: '\u4f59\u989d\u4e0d\u8db3' }).exhausted, false);
  assert.equal(quotaFrom({ error_msg: '\u6b20\u8d39' }).exhausted, false);
  assert.equal(
    quotaFrom({ error_msg: 'Traffic limit reached', remain_flux: 0 }).exhausted,
    true,
  );
  assert.equal(
    quotaFrom({ error_msg: 'Plan traffic limit: 100 GB; remaining traffic: 80 GB' }).exhausted,
    false,
  );

});

test('Srun adapter discovers, logs in, reports quota, and logs out', async (context) => {
  let online = false;
  let loginQuery;
  const server = http.createServer((request, response) => {
    const url = new URL(request.url, 'http://portal.test');
    response.setHeader('Content-Type', 'application/javascript');
    if (url.pathname === '/cgi-bin/rad_user_info') {
      const data = online
        ? { error: 'ok', user_name: '20260001', online_ip: '10.5.91.121', remain_flux: 2048 }
        : { error: 'not_online_error', client_ip: '10.5.91.121' };
      response.end(`${url.searchParams.get('callback')}(${JSON.stringify(data)})`);
      return;
    }
    if (url.pathname === '/cgi-bin/get_challenge') {
      response.end(
        `${url.searchParams.get('callback')}(${JSON.stringify({
          error: 'ok',
          challenge: '0123456789abcdef0123456789abcdef01234567',
          client_ip: '10.5.91.121',
        })})`,
      );
      return;
    }
    if (url.pathname === '/cgi-bin/srun_portal') {
      if (url.searchParams.get('action') === 'login') {
        loginQuery = url.searchParams;
        online = true;
      } else if (url.searchParams.get('action') === 'logout') {
        online = false;
      }
      response.end(`${url.searchParams.get('callback')}({"error":"ok"})`);
      return;
    }
    response.setHeader('Content-Type', 'text/html');
    response.end(online ? '<a href="/logout">Logout</a>' : '<form></form>');
  });
  const port = await listen(server);
  context.after(() => close(server));

  const portal = new PortalClient({
    baseUrls: [`http://portal.test:${port}`],
    address: '127.0.0.1',
    adapter: 'srun',
    acId: '1',
    n: '200',
    type: '1',
    encVer: 'srun_bx1',
    requestTimeoutSeconds: 2,
    allowInsecureHttp: true,
  });
  const credentials = { username: '20260001', password: 'test-password' };
  assert.equal((await portal.discover()).adapter, 'srun');
  assert.equal((await portal.status()).state, 'offline');
  await portal.login(credentials);
  const status = await portal.status();
  assert.equal(status.state, 'online');
  assert.equal(status.quota.known, true);
  assert.equal(loginQuery.get('password'), '{MD5}16b6f20c5e86dde3b908a3d4109e8446');
  assert.match(loginQuery.get('info'), /^\{SRBX1\}/);
  assert.equal(loginQuery.get('ac_id'), '1');
  await portal.logout(credentials, status);
  assert.equal((await portal.status()).state, 'offline');
});

test('credential-bearing redirects are never followed across origins', async (context) => {
  let targetHit = false;
  const target = http.createServer((_request, response) => {
    targetHit = true;
    response.end('unexpected');
  });
  const targetPort = await listen(target);
  context.after(() => close(target));

  const source = http.createServer((_request, response) => {
    response.statusCode = 302;
    response.setHeader('Location', `http://127.0.0.1:${targetPort}/steal`);
    response.end('redirect');
  });
  const sourcePort = await listen(source);
  context.after(() => close(source));

  const response = await requestDirect(`http://127.0.0.1:${sourcePort}/login`, {
    method: 'POST',
    body: 'username=u&password=p',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  });
  assert.equal(response.statusCode, 302);
  assert.equal(targetHit, false);
});

test('Srun actions reject non-2xx responses even when the body looks successful', async (context) => {
  const server = http.createServer((request, response) => {
    const url = new URL(request.url, 'http://portal.test');
    if (url.pathname === '/cgi-bin/rad_user_info') {
      response.end(`${url.searchParams.get('callback')}({"error":"not_online_error"})`);
      return;
    }
    if (url.pathname === '/cgi-bin/get_challenge') {
      response.statusCode = 503;
      response.end(
        `${url.searchParams.get('callback')}({"error":"ok","challenge":"fake","client_ip":"10.0.0.1"})`,
      );
      return;
    }
    response.statusCode = 404;
    response.end('not found');
  });
  const port = await listen(server);
  context.after(() => close(server));
  const portal = new PortalClient({
    baseUrls: [`http://portal.test:${port}`],
    address: '127.0.0.1',
    adapter: 'srun',
    acId: '1',
    requestTimeoutSeconds: 2,
    allowInsecureHttp: true,
  });
  await portal.discover();
  await assert.rejects(
    portal.login({ username: '20260001', password: 'test-password' }),
    /Portal challenge returned HTTP 503/,
  );
});

test('HTTP portal URLs require an explicit insecure transport opt-in', async () => {
  const portal = new PortalClient({
    baseUrls: ['http://portal.test'],
    address: '127.0.0.1',
    adapter: 'srun',
    requestTimeoutSeconds: 1,
    allowInsecureHttp: false,
  });
  await assert.rejects(portal.discover(), /insecure HTTP is disabled/);
});
