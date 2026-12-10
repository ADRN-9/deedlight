const state = globalThis.__deedlightEffects = {
  envReads: 0,
  envAccesses: 0,
  envWrites: 0,
  envDeletes: 0,
  envDefines: 0,
  envEnumerations: 0,
  envReplacements: 0,
  networkAttempts: 0,
  filesystemAttempts: 0,
};

const originalEnv = process.env;
const instrumentedEnv = new Proxy(originalEnv, {
  get(target, key) {
    state.envReads += 1;
    return target[key];
  },
  set(target, key, value) {
    state.envWrites += 1;
    throw new Error("PROCESS_ENV_WRITE_BLOCKED_BY_TEST_HARNESS");
  },
  deleteProperty() {
    state.envDeletes += 1;
    throw new Error("PROCESS_ENV_DELETE_BLOCKED_BY_TEST_HARNESS");
  },
  defineProperty() {
    state.envDefines += 1;
    throw new Error("PROCESS_ENV_DEFINE_BLOCKED_BY_TEST_HARNESS");
  },
  ownKeys(target) {
    state.envEnumerations += 1;
    return Object.keys(target);
  },
  getOwnPropertyDescriptor(target, key) {
    state.envEnumerations += 1;
    if (!(key in target)) return undefined;
    return { configurable: true, enumerable: true, writable: true, value: target[key] };
  },
  has(target, key) {
    state.envEnumerations += 1;
    return key in target;
  },
});
Object.defineProperty(process, "env", {
  configurable: false,
  enumerable: true,
  get() {
    state.envAccesses += 1;
    return instrumentedEnv;
  },
  set() {
    state.envReplacements += 1;
    throw new Error("PROCESS_ENV_REPLACEMENT_BLOCKED_BY_TEST_HARNESS");
  },
});

const blocked = (label) => function blockedOperation() {
  state.filesystemAttempts += label === "FILESYSTEM" ? 1 : 0;
  state.networkAttempts += label === "NETWORK" ? 1 : 0;
  throw new Error(label + "_BLOCKED_BY_TEST_HARNESS");
};

const fs = require("node:fs");
const fsp = require("node:fs/promises");
const filesystemMethods = [
  "access", "accessSync", "appendFile", "appendFileSync", "chmod", "chmodSync", "cp", "cpSync",
  "chown", "chownSync", "copyFile", "copyFileSync", "createReadStream",
  "createWriteStream", "exists", "existsSync", "fchmod", "fchmodSync", "fchown", "fchownSync", "fstat", "fstatSync", "ftruncate", "ftruncateSync", "futimes", "futimesSync", "glob", "globSync", "link",
  "linkSync", "lstat", "lstatSync", "mkdir", "mkdirSync", "mkdtemp",
  "mkdtempSync", "open", "openSync", "opendir", "opendirSync", "readFile",
  "readFileSync", "readlink", "readlinkSync", "readdir", "readdirSync",
  "realpath", "realpathSync", "rename", "renameSync", "rm", "rmSync",
  "rmdir", "rmdirSync", "stat", "statSync", "statfs", "statfsSync", "read", "readSync", "readv", "readvSync", "write", "writeSync", "writev", "writevSync",
  "symlink", "symlinkSync", "truncate", "truncateSync", "unlink", "unlinkSync",
  "unwatchFile", "utimes", "utimesSync", "watch", "watchFile", "writeFile",
  "writeFileSync", "openAsBlob"
];
for (const name of filesystemMethods) {
  if (typeof fs[name] === "function") fs[name] = blocked("FILESYSTEM");
}
for (const name of [
  "access", "appendFile", "chmod", "chown", "copyFile", "cp", "glob", "link",
  "lstat", "mkdir", "mkdtemp", "open", "opendir", "readFile", "readlink",
  "readdir", "realpath", "rename", "rm", "rmdir", "stat", "statfs",
  "symlink", "truncate", "unlink", "utimes", "watch", "writeFile"
]) {
  if (typeof fsp[name] === "function") fsp[name] = blocked("FILESYSTEM");
}

const net = require("node:net");
const tls = require("node:tls");
const http = require("node:http");
const https = require("node:https");
const dns = require("node:dns");
const dgram = require("node:dgram");
const http2 = require("node:http2");
const blockedNetwork = blocked("NETWORK");
net.Socket.prototype.connect = blockedNetwork;
net.createConnection = blockedNetwork;
net.createServer = blockedNetwork;
tls.connect = blockedNetwork;
tls.createServer = blockedNetwork;
http.request = blockedNetwork;
http.get = blockedNetwork;
http.createServer = blockedNetwork;
https.request = blockedNetwork;
https.get = blockedNetwork;
https.createServer = blockedNetwork;
http2.connect = blockedNetwork;
http2.createServer = blockedNetwork;
http2.createSecureServer = blockedNetwork;
dgram.createSocket = blockedNetwork;
dns.lookup = blockedNetwork;
dns.resolve = blockedNetwork;
dns.resolve4 = blockedNetwork;
dns.resolve6 = blockedNetwork;
dns.resolveAny = blockedNetwork;
globalThis.fetch = blockedNetwork;
if (globalThis.WebSocket) globalThis.WebSocket = class { constructor() { blockedNetwork(); } };

if (typeof fs.realpath?.native === "function") fs.realpath.native = blocked("FILESYSTEM");
if (typeof fs.realpathSync?.native === "function") fs.realpathSync.native = blocked("FILESYSTEM");
state.instrumentation = { fs, fsp, net, tls, http, https, dns, dgram, http2 };
