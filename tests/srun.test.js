'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const {
  SRUN_BASE64,
  buildLoginParameters,
  srunBase64,
  xEncode,
} = require('../src/srun');

const credentials = {
  username: '20260001',
  password: 'test-password',
  ip: '10.5.91.121',
  acId: '1',
  token: '0123456789abcdef0123456789abcdef01234567',
};

const expectedHex =
  '5a7ffcb50c8d67e333a2d7f87a233e2307ddf993ac8e16f5d980189bb0de7c09' +
  'b87c6772b8f50a1ef380465f432ceefa06852707d49c593faae49e001c407a9f' +
  'c8b08ce1c73bea314a67e45f02e985fb1b3f98d14eb59c72a35a016361f7fba' +
  'dbfe647feb41978a2c312b3e8';
const expectedInfo =
  '{SRBX1}aqA4f+x01Q9z/fsDrX9Q2vsnQ1ybkTWjIZLZUEJrsLUDsCnxKgH8NwyLhp5JGy' +
  'EBV/HqV5mMaFQdeRDLNPVBq4XvkyNNyQ/6mUsYcvG3TsbWgekhFlaMMd0OLa0T5' +
  'AKfwQ1NAl+1r8GJPlg/';

test('Srun alphabet has all 64 unique symbols', () => {
  assert.equal(SRUN_BASE64.length, 64);
  assert.equal(new Set(SRUN_BASE64).size, 64);
});

test('xEncode matches an independently calculated fixed vector', () => {
  const infoJson = JSON.stringify({
    username: credentials.username,
    password: credentials.password,
    ip: credentials.ip,
    acid: credentials.acId,
    enc_ver: 'srun_bx1',
  });
  const encoded = xEncode(infoJson, credentials.token);
  assert.equal(Buffer.from(encoded, 'latin1').toString('hex'), expectedHex);
  assert.equal(`{SRBX1}${srunBase64(encoded)}`, expectedInfo);
});

test('login parameters contain the expected hashes and configured protocol values', () => {
  const parameters = buildLoginParameters(credentials);
  assert.equal(parameters.password, '{MD5}16b6f20c5e86dde3b908a3d4109e8446');
  assert.equal(parameters.chksum, '0a4cfc54d374c0ced528cba853e9236db1f625ee');
  assert.equal(parameters.info, expectedInfo);
  assert.equal(parameters.n, '200');
  assert.equal(parameters.type, '1');

  const custom = buildLoginParameters({
    ...credentials,
    n: 117,
    type: 2,
    encVer: 'custom_version',
  });
  assert.equal(custom.n, '117');
  assert.equal(custom.type, '2');
  assert.notEqual(custom.info, parameters.info);
  assert.notEqual(custom.chksum, parameters.chksum);
});
