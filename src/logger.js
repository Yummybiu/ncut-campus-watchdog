'use strict';

const fs = require('node:fs');
const path = require('node:path');

function rotate(logPath, maxBytes, keepFiles) {
  let size = 0;
  try {
    size = fs.statSync(logPath).size;
  } catch (error) {
    if (error.code !== 'ENOENT') {
      throw error;
    }
  }
  if (size < maxBytes) {
    return;
  }

  for (let index = keepFiles - 1; index >= 1; index -= 1) {
    const source = `${logPath}.${index}`;
    const target = `${logPath}.${index + 1}`;
    if (fs.existsSync(source)) {
      fs.renameSync(source, target);
    }
  }
  fs.renameSync(logPath, `${logPath}.1`);
}

function createLogger({ logPath, maxBytes = 2 * 1024 * 1024, keepFiles = 3, consoleOutput = false }) {
  fs.mkdirSync(path.dirname(logPath), { recursive: true });

  function write(level, message, fields = {}) {
    const safeFields = {};
    for (const [key, value] of Object.entries(fields)) {
      if (!/password|credential|cookie|token|secret|chksum|info/i.test(key)) {
        safeFields[key] = value;
      }
    }

    const entry = {
      time: new Date().toISOString(),
      level,
      message,
      ...safeFields,
    };
    rotate(logPath, maxBytes, keepFiles);
    const line = JSON.stringify(entry);
    fs.appendFileSync(logPath, `${line}\n`, 'utf8');
    if (consoleOutput) {
      process.stdout.write(`${line}\n`);
    }
  }

  return {
    debug: (message, fields) => write('debug', message, fields),
    info: (message, fields) => write('info', message, fields),
    warn: (message, fields) => write('warn', message, fields),
    error: (message, fields) => write('error', message, fields),
  };
}

module.exports = { createLogger };
