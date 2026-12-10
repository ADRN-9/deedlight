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
  set() {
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
const observeRead = (original) => function observedFilesystemRead(...args) {
  state.filesystemAttempts += 1;
  return original.apply(this, args);
};
const observeOpen = (original) => function observedFilesystemOpen(...args) {
  state.filesystemAttempts += 1;
  const flags = args.length > 1 ? args[1] : "r";
  const readOnly = flags === 0 || flags === "r" || flags === "rs";
  if (!readOnly) throw new Error("FILESYSTEM_WRITE_OPEN_BLOCKED_BY_TEST_HARNESS");
  return original.apply(this, args);
};

const fs = require("node:fs");
const fsp = require("node:fs/promises");
const originalRealpathNative = fs.realpath?.native;
const originalRealpathSyncNative = fs.realpathSync?.native;
const fsReadMethods = [
  "access", "accessSync", "exists", "existsSync", "fstat", "fstatSync",
  "glob", "globSync", "lstat", "lstatSync", "openAsBlob", "opendir",
  "opendirSync", "read", "readSync", "readv", "readvSync", "readFile",
  "readFileSync", "readlink", "readlinkSync", "readdir", "readdirSync",
  "realpath", "realpathSync", "stat", "statSync", "statfs", "statfsSync"
];
for (const name of fsReadMethods) {
  if (typeof fs[name] === "function") fs[name] = observeRead(fs[name]);
}
if (typeof originalRealpathNative === "function") fs.realpath.native = observeRead(originalRealpathNative);
if (typeof originalRealpathSyncNative === "function") fs.realpathSync.native = observeRead(originalRealpathSyncNative);
for (const name of ["open", "openSync"]) {
  if (typeof fs[name] === "function") fs[name] = observeOpen(fs[name]);
}
if (typeof fs.realpath?.native === "function") fs.realpath.native = observeRead(fs.realpath.native);
if (typeof fs.realpathSync?.native === "function") fs.realpathSync.native = observeRead(fs.realpathSync.native);
if (typeof fs.createReadStream === "function") fs.createReadStream = observeRead(fs.createReadStream);

const fspReadMethods = [
  "access", "glob", "lstat", "opendir", "readFile", "readlink", "readdir",
  "realpath", "stat", "statfs"
];
for (const name of fspReadMethods) {
  if (typeof fsp[name] === "function") fsp[name] = observeRead(fsp[name]);
}
if (typeof fsp.open === "function") fsp.open = observeOpen(fsp.open);

for (const name of [
  "appendFile", "appendFileSync", "chmod", "chmodSync", "chown", "chownSync",
  "copyFile", "copyFileSync", "cp", "cpSync", "createWriteStream", "fchmod",
  "fchmodSync", "fchown", "fchownSync", "ftruncate", "ftruncateSync", "futimes",
  "futimesSync", "link", "linkSync", "mkdir", "mkdirSync", "mkdtemp",
  "mkdtempSync", "rename", "renameSync", "rm", "rmSync", "rmdir", "rmdirSync",
  "symlink", "symlinkSync", "truncate", "truncateSync", "unlink", "unlinkSync",
  "unwatchFile", "utimes", "utimesSync", "watch", "watchFile", "write",
  "writeFile", "writeFileSync", "writeSync", "writev", "writevSync"
]) {
  if (typeof fs[name] === "function") fs[name] = blocked("FILESYSTEM");
}
for (const name of [
  "appendFile", "chmod", "chown", "copyFile", "cp", "link", "mkdir",
  "mkdtemp", "rename", "rm", "rmdir", "symlink", "truncate", "unlink",
  "utimes", "writeFile"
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

state.instrumentation = { fs, fsp, net, tls, http, https, dns, dgram, http2 };
