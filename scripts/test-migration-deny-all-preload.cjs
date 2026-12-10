const net = require("node:net");
const tls = require("node:tls");
const http = require("node:http");
const https = require("node:https");
const dns = require("node:dns");
const fs = require("node:fs");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const Module = module.constructor;

const helperPath = path.resolve(process.cwd(), "scripts/migration-deny-all.mjs");
const helperUrl = pathToFileURL(helperPath).href;
globalThis.__deedlightEffects = {
  envReads: [],
  envWrites: 0,
  networkAttempts: 0,
  filesystemAttempts: 0,
  filesystemEvents: [],
  moduleImports: [],
  moduleLoads: [],
  moduleWatchUrls: new Set([helperUrl]),
  moduleWatchFiles: new Set([helperPath]),
  instrumentationFailures: [],
  instrumentationSelfTest: false,
  moduleHooksInstalled: false
};
const state = globalThis.__deedlightEffects;
const blockedNetwork = () => { state.networkAttempts += 1; throw new Error("NETWORK_ACCESS_BLOCKED_BY_TEST_HARNESS"); };
const blockedFs = (name, original) => function (...args) {
  const fromHelper = (new Error().stack || "").includes(helperPath);
  if (!state.instrumentationSelfTest && !fromHelper) return Reflect.apply(original, this, args);
  state.filesystemAttempts += 1;
  state.filesystemEvents.push(name);
  throw new Error("FILESYSTEM_ACCESS_BLOCKED_BY_TEST_HARNESS");
};

net.Socket.prototype.connect = blockedNetwork;
net.connect = blockedNetwork;
net.createConnection = blockedNetwork;
tls.connect = blockedNetwork;
http.request = blockedNetwork;
http.get = blockedNetwork;
https.request = blockedNetwork;
https.get = blockedNetwork;
dns.lookup = blockedNetwork;
dns.resolve = blockedNetwork;
dns.resolve4 = blockedNetwork;
dns.resolve6 = blockedNetwork;
globalThis.fetch = blockedNetwork;
if (globalThis.WebSocket) globalThis.WebSocket = class { constructor() { blockedNetwork(); } };

const fsMethods = [
  "access", "accessSync", "appendFile", "appendFileSync", "chmod", "chmodSync", "chown", "chownSync",
  "copyFile", "copyFileSync", "cp", "cpSync", "createReadStream", "createWriteStream", "exists", "existsSync",
  "fchmod", "fchmodSync", "fchown", "fchownSync", "fdatasync", "fdatasyncSync", "fstat", "fstatSync",
  "fsync", "fsyncSync", "ftruncate", "ftruncateSync", "futimes", "futimesSync", "lchmod", "lchmodSync",
  "lchown", "lchownSync", "link", "linkSync", "lstat", "lstatSync", "lutimes", "lutimesSync",
  "mkdir", "mkdirSync", "mkdtemp", "mkdtempSync", "open", "openSync", "opendir", "opendirSync",
  "read", "readSync", "readdir", "readdirSync", "readFile", "readFileSync", "readlink", "readlinkSync",
  "realpath", "realpathSync", "rename", "renameSync", "rm", "rmSync", "rmdir", "rmdirSync",
  "stat", "statSync", "statfs", "statfsSync", "symlink", "symlinkSync", "truncate", "truncateSync",
  "unlink", "unlinkSync", "unwatchFile", "utimes", "utimesSync", "watch", "watchFile", "write", "writeSync",
  "writeFile", "writeFileSync"
];
const promiseFsMethods = [
  "access", "appendFile", "chmod", "chown", "copyFile", "cp", "lchmod", "lchown", "link", "lstat",
  "lutimes", "mkdir", "mkdtemp", "open", "opendir", "readFile", "readdir", "readlink", "realpath",
  "rename", "rm", "rmdir", "stat", "statfs", "symlink", "truncate", "unlink", "utimes", "watch", "writeFile"
];
function patchMethods(target, names, prefix) {
  for (const name of names) {
    let current;
    try { current = target[name]; } catch { continue; }
    if (typeof current !== "function") continue;
    const replacement = blockedFs(prefix + "." + name, current);
    try {
      Object.defineProperty(target, name, { configurable: true, enumerable: true, writable: true, value: replacement });
      if (target[name] !== replacement) throw new Error("replacement did not stick");
    } catch (error) {
      state.instrumentationFailures.push(prefix + "." + name + ": " + String(error));
    }
  }
}
patchMethods(fs, fsMethods, "fs");
patchMethods(fs.promises, promiseFsMethods, "fs.promises");

const originalEnv = process.env;
const envProxy = new Proxy(originalEnv, {
  get(target, key) { state.envReads.push(String(key)); return Reflect.get(target, key, target); },
  set(target, key) { state.envWrites += 1; throw new Error("ENVIRONMENT_MUTATION_BLOCKED_BY_TEST_HARNESS: " + String(key)); },
  deleteProperty(target, key) { state.envWrites += 1; throw new Error("ENVIRONMENT_MUTATION_BLOCKED_BY_TEST_HARNESS: " + String(key)); },
  defineProperty(target, key) { state.envWrites += 1; throw new Error("ENVIRONMENT_MUTATION_BLOCKED_BY_TEST_HARNESS: " + String(key)); },
  setPrototypeOf() { state.envWrites += 1; throw new Error("ENVIRONMENT_MUTATION_BLOCKED_BY_TEST_HARNESS"); },
  preventExtensions() { state.envWrites += 1; throw new Error("ENVIRONMENT_MUTATION_BLOCKED_BY_TEST_HARNESS"); },
  ownKeys(target) { state.envReads.push("*ownKeys*"); return Reflect.ownKeys(target); },
  getOwnPropertyDescriptor(target, key) { state.envReads.push("*descriptor:" + String(key)); return Reflect.getOwnPropertyDescriptor(target, key); },
  has(target, key) { state.envReads.push("*has:" + String(key)); return Reflect.has(target, key); }
});
try {
  Object.defineProperty(process, "env", {
    configurable: false,
    enumerable: true,
    get() { return envProxy; },
    set() { state.envWrites += 1; throw new Error("ENVIRONMENT_OBJECT_REPLACEMENT_BLOCKED_BY_TEST_HARNESS"); }
  });
} catch (error) {
  state.instrumentationFailures.push("process.env proxy: " + String(error));
}

const originalLoad = Module._load;
Module._load = function (request, parent, isMain) {
  if (parent?.filename && state.moduleWatchFiles.has(parent.filename)) {
    state.moduleLoads.push({ request: String(request), parent: parent.filename });
    throw new Error("MODULE_IMPORT_BLOCKED_BY_TEST_HARNESS");
  }
  return Reflect.apply(originalLoad, this, [request, parent, isMain]);
};
if (typeof Module.registerHooks === "function") {
  try {
    Module.registerHooks({
      resolve(specifier, context, nextResolve) {
        if (context.parentURL && state.moduleWatchUrls.has(context.parentURL)) {
          state.moduleImports.push({ specifier: String(specifier), parentURL: context.parentURL });
          throw new Error("MODULE_IMPORT_BLOCKED_BY_TEST_HARNESS");
        }
        return nextResolve(specifier, context);
      }
    });
    state.moduleHooksInstalled = true;
  } catch (error) {
    state.instrumentationFailures.push("module.registerHooks: " + String(error));
  }
} else {
  state.instrumentationFailures.push("module.registerHooks unavailable");
}
