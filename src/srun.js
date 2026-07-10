'use strict';

const crypto = require('node:crypto');

const STANDARD_BASE64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const SRUN_BASE64 = 'LVoJPiCN2R8G90yg+hmFHuacZ1OWMnrsSTXkYpUq/3dlbfKwv6xztjI7DeBE45QA';

function stringToUint32Array(value, includeLength) {
  const result = [];
  for (let index = 0; index < value.length; index += 4) {
    result[index >>> 2] =
      value.charCodeAt(index) |
      (value.charCodeAt(index + 1) << 8) |
      (value.charCodeAt(index + 2) << 16) |
      (value.charCodeAt(index + 3) << 24);
  }
  if (includeLength) {
    result[result.length] = value.length;
  }
  return result;
}

function uint32ArrayToString(values) {
  const bytes = [];
  for (const value of values) {
    bytes.push(
      String.fromCharCode(
        value & 0xff,
        (value >>> 8) & 0xff,
        (value >>> 16) & 0xff,
        (value >>> 24) & 0xff,
      ),
    );
  }
  return bytes.join('');
}

function xEncode(value, key) {
  if (!value) {
    return '';
  }

  const values = stringToUint32Array(value, true);
  const keys = stringToUint32Array(key, false);
  while (keys.length < 4) {
    keys.push(0);
  }

  const last = values.length - 1;
  let z = values[last];
  let y = values[0];
  let sum = 0;
  const delta = 0x9e3779b9;
  let rounds = Math.floor(6 + 52 / (last + 1));

  while (rounds > 0) {
    rounds -= 1;
    sum = (sum + delta) >>> 0;
    const e = (sum >>> 2) & 3;
    let position;

    for (position = 0; position < last; position += 1) {
      y = values[position + 1];
      const mixed =
        ((z >>> 5) ^ (y << 2)) +
        (((y >>> 3) ^ (z << 4)) ^ (sum ^ y)) +
        (keys[(position & 3) ^ e] ^ z);
      values[position] = (values[position] + mixed) >>> 0;
      z = values[position];
    }

    y = values[0];
    const mixed =
      ((z >>> 5) ^ (y << 2)) +
      (((y >>> 3) ^ (z << 4)) ^ (sum ^ y)) +
      (keys[(position & 3) ^ e] ^ z);
    values[last] = (values[last] + mixed) >>> 0;
    z = values[last];
  }

  return uint32ArrayToString(values);
}

function srunBase64(binaryValue) {
  const standard = Buffer.from(binaryValue, 'latin1').toString('base64');
  let translated = '';
  for (const character of standard) {
    const index = STANDARD_BASE64.indexOf(character);
    translated += index === -1 ? character : SRUN_BASE64[index];
  }
  return translated;
}

function hmacMd5(value, key) {
  return crypto.createHmac('md5', key).update(value, 'utf8').digest('hex');
}

function sha1(value) {
  return crypto.createHash('sha1').update(value, 'utf8').digest('hex');
}

function buildLoginParameters({
  username,
  password,
  ip,
  acId,
  token,
  n = '200',
  type = '1',
  encVer = 'srun_bx1',
}) {
  n = String(n);
  type = String(type);
  const infoObject = {
    username,
    password,
    ip,
    acid: String(acId),
    enc_ver: encVer,
  };
  const info = `{SRBX1}${srunBase64(xEncode(JSON.stringify(infoObject), token))}`;
  const passwordHash = hmacMd5(password, token);
  const checksumSource = [
    username,
    passwordHash,
    String(acId),
    ip,
    n,
    type,
    info,
  ]
    .map((part) => token + part)
    .join('');

  return {
    action: 'login',
    username,
    password: `{MD5}${passwordHash}`,
    ac_id: String(acId),
    ip,
    chksum: sha1(checksumSource),
    info,
    n,
    type,
    os: 'Windows 10',
    name: 'Windows',
    double_stack: '0',
  };
}

module.exports = {
  SRUN_BASE64,
  buildLoginParameters,
  hmacMd5,
  sha1,
  srunBase64,
  xEncode,
};
