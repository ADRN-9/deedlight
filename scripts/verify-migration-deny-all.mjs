import { readdirSync, readFileSync, lstatSync, realpathSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { parseDocument } from "yaml";
import { parse as parseJs } from "acorn";
import ts from "typescript";

const DEFAULT_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const CHILD_APIS = new Set(["spawn", "spawnSync", "exec", "execSync", "execFile", "execFileSync", "fork", "execa", "execaSync", "crossSpawn"]);
const FORBIDDEN_MODULES = new Set(["child_process", "module", "vm", "worker_threads", "execa", "cross-spawn", "shelljs", "zx", "tinyexec", "spawn-command"]);
function isForbiddenModule(spec) {
  const normalized = spec.startsWith("node:") ? spec.slice(5) : spec;
  const packageName = normalized.startsWith("@") ? normalized.split("/").slice(0, 2).join("/") : normalized.split("/")[0];
  return FORBIDDEN_MODULES.has(normalized) || FORBIDDEN_MODULES.has(packageName);
}
const ALLOWED = new Set(["npm", "npx", "node", "bash", "sh", "python", "python3", "ruby", "pwsh", "git", "test", "[", "set", "sudo", "apt-get", "psql", "pg_isready", "opennextjs-cloudflare", "wrangler", "tsc", "next", "echo", "printf", "mkdir", "cp", "mv", "rm", "cat", "grep", "sed", "awk", "sleep", "hostname", "uname"]);
const FORBIDDEN = /(?:^|[/\s])(?:supabase|pg_dump|pg_restore|pg_ctl|pgcli|createdb|dropdb|dbmate|atlas|goose|sqitch|tern|migrate-mongo|mysql|mongosh|mongodump|flyway|liquibase)(?:$|[/\s])/i;
const FORBIDDEN_DB = /(?:^|\s)(?:db\s+(?:push|reset|execute|diff|lint)|migration\s+(?:up|repair|run)|link)(?:$|\s)/i;
const FUNCTION_CONSTRUCTOR_NAME = "Func" + "tion";
const SENSITIVE_ENV_NAME = /(?:TOKEN|SECRET|PASSWORD|PRIVATE|SERVICE_ROLE|API_KEY|DATABASE_URL|DB_URL|PG(?:HOST|PORT|DATABASE|SERVICE|SERVICEFILE|OPTIONS|PASSFILE)|SIGNING|KMS|SUPABASE_PROJECT_REF|CLOUDFLARE_ACCOUNT_ID|DELIVERY_FROM_EMAIL|RESEND)/i;
const NODE_PRELOAD_OPTIONS = new Set(["--import", "--require", "--loader", "--experimental-loader", "-r"]);
const NODE_VALUE_OPTIONS = new Set(["--allow-fs-read","--allow-fs-write","--conditions","--cpu-prof-dir","--cpu-prof-name","--diagnostic-dir","--disable-warning","--dns-result-order","--env-file","--env-file-if-exists","--heapsnapshot-near-heap-limit","--heapsnapshot-signal","--icu-data-dir","--input-type","--inspect-port","--max-http-header-size","--max-old-space-size","--max-semi-space-size","--openssl-config","--policy-integrity","--redirect-warnings","--report-dir","--report-filename","--report-signal","--security-revert","--test-concurrency","--test-name-pattern","--test-reporter","--test-reporter-destination","--test-skip-pattern","--test-timeout","--title","--tls-cipher-list","--trace-event-categories","--trace-event-file-pattern","--unhandled-rejections","--watch-path"]);
const NODE_FLAG_OPTIONS = new Set(["--enable-source-maps","--experimental-default-config-file","--experimental-default-type","--experimental-detect-module","--experimental-global-customevent","--experimental-global-webcrypto","--experimental-import-meta-resolve","--experimental-network-inspection","--experimental-require-module","--experimental-strip-types","--experimental-test-coverage","--experimental-transform-types","--experimental-vm-modules","--experimental-wasm-modules","--force-fips","--frozen-intrinsics","--no-addons","--no-deprecation","--no-warnings","--pending-deprecation","--permission","--preserve-symlinks","--preserve-symlinks-main","--report-compact","--report-on-fatalerror","--report-on-signal","--test","--test-only","--throw-deprecation","--trace-deprecation","--trace-warnings","--use-bundled-ca","--use-openssl-ca","--watch","--watch-preserve-output"]);
const SCRIPT_PATH = /\.(?:mjs|cjs|js|mts|cts|ts|tsx)$/i;

export class MigrationVerifierError extends Error {
  constructor(message) { super(message); this.name = "MigrationVerifierError"; }
}
function fail(message) { throw new MigrationVerifierError(message); }
function read(file) { return readFileSync(file, "utf8"); }
function safeFile(root, rel, label) {
  const absolute = path.resolve(root, rel);
  if (absolute !== root && !absolute.startsWith(root + path.sep)) fail(label + " escapes repository: " + rel);
  let stat;
  try { stat = lstatSync(absolute); } catch { fail(label + " missing: " + rel); }
  if (!stat.isFile() || stat.isSymbolicLink()) fail(label + " must be a regular non-symlink file: " + rel);
  const real = realpathSync(absolute);
  if (!real.startsWith(root + path.sep)) fail(label + " resolves outside repository: " + rel);
  return real;
}
function yamlFile(file) {
  const doc = parseDocument(read(file), { uniqueKeys: true, strict: true, maxAliasCount: 0 });
  if (doc.errors.length) fail("Unsupported YAML " + file + ": " + doc.errors.map(e => e.message).join("; "));
  const value = doc.toJS({ maxAliasCount: 0 });
  if (!value || typeof value !== "object" || Array.isArray(value)) fail("YAML root must be a mapping: " + file);
  return value;
}
function words(line, label) {
  const out = [];
  let current = "", quote = "", escape = false;
  for (const ch of line) {
    if (escape) { current += ch; escape = false; continue; }
    if (ch === "\\" && quote !== "'") { escape = true; continue; }
    if (quote) { if (ch === quote) quote = ""; else current += ch; continue; }
    if (ch === "'" || ch === '"') { quote = ch; continue; }
    if (/\s/.test(ch)) { if (current) { out.push(current); current = ""; } continue; }
    current += ch;
  }
  if (escape || quote) fail("Unsupported shell quoting in " + label);
  if (current) out.push(current);
  return out;
}
function shellParts(source, label) {
  if (/\b(?:eval|exec|trap|alias|function)\b|\b(?:bash|sh)\s+-c\b|<\(/i.test(source) || source.includes(String.fromCharCode(96))) fail("Unsupported dynamic shell construct in " + label);
  const normalized = source.replace(/\\\r?\n/g, " ");
  return normalized.split(/\r?\n|&&|\|\||[;|]/).map(s => s.trim()).filter(Boolean);
}
function checkTokens(parts, label) {
  const text = parts.join(" ").toLowerCase();
  if (FORBIDDEN.test(text) || FORBIDDEN_DB.test(text) || /(?:prisma|drizzle-kit|knex|sequelize|typeorm)\s+(?:migrate|migration|db:migrate)/i.test(text)) fail("Migration/database execution token in " + label + ": " + text);
}
function resolveLocal(root, fromDir, spec, label) {
  if (!spec || /[$*?{}]/.test(spec)) fail("Dynamic local reference in " + label);
  const base = path.resolve(fromDir, spec);
  if (base !== root && !base.startsWith(root + path.sep)) fail("Local reference escapes repository in " + label);
  const candidates = path.extname(base) ? [base] : [base, ...[".mjs", ".js", ".cjs", ".mts", ".cts", ".ts", ".tsx", ".sh", ".bash", ".py", ".rb", ".ps1", ".cmd", ".bat"].map(e => base + e), path.join(base, "index.js"), path.join(base, "index.mjs")];
  for (const candidate of candidates) {
    try { return safeFile(root, path.relative(root, candidate), label); } catch {}
  }
  fail("Unresolved local reference " + spec + " in " + label);
}
function walk(node, visit, parent = null) {
  if (!node || typeof node !== "object") return;
  if (typeof node.type === "string") visit(node, parent);
  for (const [key, value] of Object.entries(node)) {
    if (["start", "end", "loc"].includes(key)) continue;
    if (Array.isArray(value)) value.forEach(v => walk(v, visit, node));
    else if (value && typeof value === "object") walk(value, visit, node);
  }
}
function analyzeJs(root, file, visited) {
  if (visited.has(file)) return;
  visited.add(file);
  let ast;
  try { ast = parseJs(read(file), { ecmaVersion: "latest", sourceType: "module", allowHashBang: true }); }
  catch (e) { fail("Cannot parse reachable JS " + path.relative(root, file) + ": " + e.message); }
  const imports = [];
  const stringAliases = new Map();
  walk(ast, node => { if (node.type === "VariableDeclarator" && node.id.type === "Identifier" && node.init) { const value=staticStringJs(node.init,stringAliases); if(value!==null) stringAliases.set(node.id.name,value); } });
  walk(ast, (node, parent) => {
    if (["ImportDeclaration", "ExportNamedDeclaration", "ExportAllDeclaration"].includes(node.type) && node.source) {
      const spec = node.source.value;
      if (typeof spec !== "string") fail("Non-static import in " + path.relative(root, file));
      if (isForbiddenModule(spec)) fail("Child-process/module loader import in " + path.relative(root, file));
      if (spec.startsWith(".")) imports.push(path.resolve(path.dirname(file), spec));
      else if (spec.startsWith("@/")) imports.push(path.resolve(root, spec.slice(2)));
    }
    if (node.type === "ImportExpression") {
      if (node.source.type !== "Literal" || typeof node.source.value !== "string") fail("Computed dynamic import in " + path.relative(root, file));
      const spec = node.source.value;
      if (isForbiddenModule(spec)) fail("Dynamic process/module import in " + path.relative(root, file));
      if (spec.startsWith(".")) imports.push(path.resolve(path.dirname(file), spec));
      else if (spec.startsWith("@/")) imports.push(path.resolve(root, spec.slice(2)));
    }
    if (node.type === "CallExpression" && node.callee.type === "Identifier" && node.callee.name === "require") {
      const arg = node.arguments[0];
      if (!arg || arg.type !== "Literal" || typeof arg.value !== "string") fail("Computed require() in " + path.relative(root, file));
      if (isForbiddenModule(arg.value)) fail("Child-process/module loader require in " + path.relative(root, file));
      if (arg.value.startsWith(".")) imports.push(path.resolve(path.dirname(file), arg.value));
      else if (arg.value.startsWith("@/")) imports.push(path.resolve(root, arg.value.slice(2)));
    }
    if (node.type === "Identifier" && node.name === "require" &&
        !(parent && parent.type === "CallExpression" && parent.callee === node)) fail("Aliased/dynamic require reference in " + path.relative(root, file));
    if (node.type === "Identifier" && node.name === FUNCTION_CONSTRUCTOR_NAME) fail("Dynamic function-constructor reference in " + path.relative(root, file));
    if (node.type === "Identifier" && node.name === "execve") fail("process.execve execution API in " + path.relative(root, file));
    if (node.type === "MemberExpression") {
      const property = node.computed ? (staticStringJs(node.property,stringAliases) ?? "") : (node.property.type === "Identifier" ? node.property.name : "");
      if (property === FUNCTION_CONSTRUCTOR_NAME) fail("Dynamic function-constructor member access in " + path.relative(root, file));
      if (property === "execve") fail("process.execve execution API in " + path.relative(root, file));
      if (["require", "binding", "dlopen", "mainModule"].includes(property)) fail("Indirect process/module loader API in " + path.relative(root, file));
      if (property === "eval") fail("Dynamic code execution API in " + path.relative(root, file));
      if (property === "getBuiltinModule") {
        const arg = parent && parent.type === "CallExpression" && parent.arguments[0];
        if (!arg || arg.type !== "Literal" || typeof arg.value !== "string" || /^(?:node:)?(?:child_process|module|vm|worker_threads)$/.test(arg.value)) fail("Dynamic/unsafe builtin module lookup in " + path.relative(root, file));
      }
    }
    if (node.type === "CallExpression" && node.callee.type === "Identifier" && CHILD_APIS.has(node.callee.name)) fail("Child-process API " + node.callee.name + " in " + path.relative(root, file));
    if (node.type === "MemberExpression" && node.property.type === "Identifier" && ["require", "binding", "dlopen", "mainModule"].includes(node.property.name) && node.object.type === "Identifier" && ["module", "process"].includes(node.object.name)) fail("Indirect process/module loader API in " + path.relative(root, file));
    if ((node.type === "CallExpression" || node.type === "NewExpression") && node.callee.type === "Identifier" && node.callee.name === "eval") fail("Dynamic code execution in " + path.relative(root, file));
    if (node.type === "CallExpression" && node.callee.type === "MemberExpression") {
      const owner=node.callee.object, member=node.callee.computed?staticStringJs(node.callee.property,stringAliases):(node.callee.property.type==="Identifier"?node.callee.property.name:"");
      const lookup=(owner.type==="Identifier"&&owner.name==="Reflect"&&member==="get")||(owner.type==="Identifier"&&owner.name==="Object"&&member==="getOwnPropertyDescriptor");
      if(lookup&&node.arguments.some(arg=>staticStringJs(arg,stringAliases)===FUNCTION_CONSTRUCTOR_NAME)) fail("Reflective dynamic function-constructor lookup in "+path.relative(root,file));
    }
    if (node.type === "CallExpression" && node.callee.type === "MemberExpression" && node.callee.object.type === "Identifier" && node.callee.object.name === "process" && node.callee.property.type === "Identifier" && node.callee.property.name === "getBuiltinModule") {
      const arg = node.arguments[0];
      if (!arg || arg.type !== "Literal" || typeof arg.value !== "string") fail("Computed builtin module lookup in " + path.relative(root, file));
      if (/^(?:node:)?(?:child_process|module|vm|worker_threads)$/.test(arg.value)) fail("Process/module loader API in " + path.relative(root, file));
    }
    if (node.type === "CallExpression" && node.callee.type === "MemberExpression" && node.callee.object.type === "Identifier" && ["Bun", "Deno"].includes(node.callee.object.name) && node.callee.property.type === "Identifier" && ["spawn", "Command", "run"].includes(node.callee.property.name)) fail("Alternate process execution API in " + path.relative(root, file));
    if (node.type === "TaggedTemplateExpression" && node.tag.type === "Identifier" && ["$", "zx"].includes(node.tag.name)) fail("Shell template execution API in " + path.relative(root, file));
    if (node.type === "NewExpression" && node.callee.type === "Identifier" && ["Worker"].includes(node.callee.name)) fail("Worker execution API in " + path.relative(root, file));
  });
  for (const spec of imports) analyzeScript(root, resolveLocal(root, root, spec, path.relative(root, file)), visited);
}
function analyzeTypeScript(root, file, visited) {
  if (visited.has(file)) return;
  visited.add(file);
  const ext = path.extname(file).toLowerCase();
  const kind = ext === ".tsx" ? ts.ScriptKind.TSX : ts.ScriptKind.TS;
  const source = ts.createSourceFile(file, read(file), ts.ScriptTarget.Latest, true, kind);
  if (source.parseDiagnostics.length) fail("Cannot parse reachable TypeScript " + path.relative(root, file));
  const imports = [];
  const stringAliases = new Map();
  function collectStrings(node) { if(ts.isVariableDeclaration(node)&&ts.isIdentifier(node.name)&&node.initializer){const value=staticStringTs(node.initializer,stringAliases);if(value!==null)stringAliases.set(node.name.text,value);} ts.forEachChild(node,collectStrings); }
  collectStrings(source);
  function inspect(node) {
    if(ts.isIdentifier(node)&&node.text===FUNCTION_CONSTRUCTOR_NAME) fail("Dynamic function-constructor reference in "+path.relative(root,file));
    if(ts.isIdentifier(node)&&node.text==="execve") fail("process.execve execution API in "+path.relative(root,file));
    if (ts.isImportDeclaration(node) && !node.importClause?.isTypeOnly) {
      if (!ts.isStringLiteral(node.moduleSpecifier)) fail("Non-static TypeScript import in " + path.relative(root, file));
      const spec = node.moduleSpecifier.text;
      if (isForbiddenModule(spec)) fail("Child-process/module loader import in " + path.relative(root, file));
      if (spec.startsWith(".")) imports.push(path.resolve(path.dirname(file), spec));
      else if (spec.startsWith("@/")) imports.push(path.resolve(root, spec.slice(2)));
    }
    if (ts.isExportDeclaration(node) && node.moduleSpecifier) {
      if (!ts.isStringLiteral(node.moduleSpecifier)) fail("Non-static TypeScript export in " + path.relative(root, file));
      const spec = node.moduleSpecifier.text;
      if (isForbiddenModule(spec)) fail("Child-process/module loader export in " + path.relative(root, file));
      if (spec.startsWith(".")) imports.push(path.resolve(path.dirname(file), spec));
      else if (spec.startsWith("@/")) imports.push(path.resolve(root, spec.slice(2)));
    }
    if (ts.isImportEqualsDeclaration(node) && ts.isExternalModuleReference(node.moduleReference)) {
      const expr = node.moduleReference.expression;
      if (!expr || !ts.isStringLiteral(expr)) fail("Computed TypeScript import-equals in " + path.relative(root, file));
      if (isForbiddenModule(expr.text)) fail("Child-process/module loader import-equals in " + path.relative(root, file));
      if (expr.text.startsWith(".")) imports.push(path.resolve(path.dirname(file), expr.text));
      else if (expr.text.startsWith("@/")) imports.push(path.resolve(root, expr.text.slice(2)));
    }
    if (ts.isCallExpression(node)) {
      if (node.expression.kind === ts.SyntaxKind.ImportKeyword) {
        const arg = node.arguments[0];
        if (!arg || !ts.isStringLiteral(arg)) fail("Computed TypeScript dynamic import in " + path.relative(root, file));
        if (isForbiddenModule(arg.text)) fail("Dynamic process/module import in " + path.relative(root, file));
        if (arg.text.startsWith(".")) imports.push(path.resolve(path.dirname(file), arg.text));
        else if (arg.text.startsWith("@/")) imports.push(path.resolve(root, arg.text.slice(2)));
      }
      if (ts.isIdentifier(node.expression) && node.expression.text === "require") {
        const arg = node.arguments[0];
        if (!arg || !ts.isStringLiteral(arg)) fail("Computed TypeScript require() in " + path.relative(root, file));
        if (isForbiddenModule(arg.text)) fail("Child-process/module loader require in " + path.relative(root, file));
        if (arg.text.startsWith(".")) imports.push(path.resolve(path.dirname(file), arg.text));
        else if (arg.text.startsWith("@/")) imports.push(path.resolve(root, arg.text.slice(2)));
      }
      if (ts.isIdentifier(node.expression) && CHILD_APIS.has(node.expression.text)) fail("Child-process API " + node.expression.text + " in " + path.relative(root, file));
      if (ts.isIdentifier(node.expression) && ["eval", "Function"].includes(node.expression.text)) fail("Dynamic code execution in " + path.relative(root, file));
      if (ts.isPropertyAccessExpression(node.expression)) {
        const prop = node.expression.name.text;
        const owner=node.expression.expression;
        const lookup=(ts.isIdentifier(owner)&&owner.text==="Reflect"&&prop==="get")||(ts.isIdentifier(owner)&&owner.text==="Object"&&prop==="getOwnPropertyDescriptor");
        if(lookup&&node.arguments.some(arg=>staticStringTs(arg,stringAliases)===FUNCTION_CONSTRUCTOR_NAME)) fail("Reflective dynamic function-constructor lookup in "+path.relative(root,file));
        if (["require", "binding", "dlopen", "mainModule"].includes(prop) || prop === "eval") fail("Indirect process execution API " + prop + " in " + path.relative(root, file));
        if(prop===FUNCTION_CONSTRUCTOR_NAME) fail("Dynamic function-constructor member access in "+path.relative(root,file));
        if(prop==="execve") fail("process.execve execution API in "+path.relative(root,file));
        if (prop === "getBuiltinModule") {
          const arg = node.arguments[0];
          if (!arg || !ts.isStringLiteral(arg) || /^(?:node:)?(?:child_process|module|vm|worker_threads)$/.test(arg.text)) fail("Dynamic/unsafe builtin module lookup in " + path.relative(root, file));
        }
      }
    }
    if (ts.isNewExpression(node) && ts.isIdentifier(node.expression) && ["Function", "Worker"].includes(node.expression.text)) fail("Dynamic/worker execution in " + path.relative(root, file));
    if (ts.isTaggedTemplateExpression(node) && ts.isIdentifier(node.tag) && ["$", "zx"].includes(node.tag.text)) fail("Shell template execution API in " + path.relative(root, file));
    if (ts.isPropertyAccessExpression(node)) {
      const prop = node.name.text;
      if (["require", "binding", "dlopen", "mainModule"].includes(prop) ) fail("Indirect process execution API " + prop + " in " + path.relative(root, file));
    }
    if (ts.isElementAccessExpression(node) && node.argumentExpression && ts.isStringLiteral(node.argumentExpression)) {
      const prop = staticStringTs(node.argumentExpression,stringAliases) ?? "";
      if (["require", "binding", "dlopen", "mainModule"].includes(prop)) fail("Computed process/module loader API in " + path.relative(root, file));
      if(prop===FUNCTION_CONSTRUCTOR_NAME) fail("Computed dynamic function-constructor access in "+path.relative(root,file));
      if(prop==="execve") fail("Computed process.execve execution API in "+path.relative(root,file));
      if (prop === "getBuiltinModule") {
        const arg = ts.isCallExpression(node.parent) ? node.parent.arguments[0] : null;
        if (!arg || !ts.isStringLiteral(arg) || /^(?:node:)?(?:child_process|module|vm|worker_threads)$/.test(arg.text)) fail("Dynamic/unsafe builtin module lookup in " + path.relative(root, file));
      }
    }
    if (ts.isIdentifier(node) && node.text === "require" &&
        !(ts.isCallExpression(node.parent) && node.parent.expression === node)) fail("Aliased/dynamic require reference in " + path.relative(root, file));
    ts.forEachChild(node, inspect);
  }
  inspect(source);
  for (const spec of imports) analyzeScript(root, resolveLocal(root, path.dirname(file), spec, path.relative(root, file)), visited);
}

function analyzeScript(root, file, visited) {
  if (visited.has(file)) return;
  const ext = path.extname(file).toLowerCase();
  if ([".mjs", ".js", ".cjs"].includes(ext)) return analyzeJs(root, file, visited);
  if ([".ts", ".tsx", ".mts", ".cts"].includes(ext)) return analyzeTypeScript(root, file, visited);
  visited.add(file);
  const source = read(file);
  if ([".py", ".rb", ".ps1", ".cmd", ".bat"].includes(ext)) fail("Unsupported referenced script language (fail closed): " + path.relative(root, file));
  analyzeShell(root, source, path.relative(root, file), visited, null, []);
}
function inspectSql(root, file, visited) {
  const absolute = safeFile(root, path.relative(root, file), path.relative(root, file));
  if (visited.has(absolute)) return;
  visited.add(absolute);
  const source = read(absolute);
  if (/\bCOPY\b[\s\S]{0,500}\bPROGRAM\b/i.test(source) ||
      /\b(?:dblink|postgres_fdw|http_get|http_post|pg_read_file|pg_write_file|lo_import|lo_export)\b/i.test(source)) {
    fail("SQL file contains an external process, network, or filesystem execution surface: " + path.relative(root, absolute));
  }
  for (const line of source.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed.startsWith("\\")) continue;
    if (/^\\set\s+ON_ERROR_STOP\s+on$/i.test(trimmed)) continue;
    const match = trimmed.match(/^\\ir\s+([^\s]+)$/i);
    if (!match) fail("Unsupported psql meta-command in " + path.relative(root, absolute) + ": " + trimmed);
    const target = match[1];
    if (target.includes("$") || target.includes("{") || target.includes("}") || path.isAbsolute(target)) fail("Dynamic/absolute SQL include in " + path.relative(root, absolute));
    const included = path.resolve(path.dirname(absolute), target);
    const relative = path.relative(root, included).split(path.sep).join("/");
    if (!/^scripts\/test-[a-z0-9-]+\.sql$/i.test(relative) &&
        !/^supabase\/migrations\/[a-z0-9._-]+\.sql$/i.test(relative)) fail("SQL include escapes the approved test/migration trees: " + relative);
    inspectSql(root, included, visited);
  }
}

function staticStringJs(node, aliases) {
  if (!node) return null;
  if (node.type === "Literal" && typeof node.value === "string") return node.value;
  if (node.type === "Identifier") return aliases.get(node.name) ?? null;
  if (node.type === "BinaryExpression" && node.operator === "+") {
    const left = staticStringJs(node.left, aliases), right = staticStringJs(node.right, aliases);
    return left !== null && right !== null ? left + right : null;
  }
  return null;
}
function staticStringTs(node, aliases) {
  if (!node) return null;
  if (ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node)) return node.text;
  if (ts.isIdentifier(node)) return aliases.get(node.text) ?? null;
  if (ts.isBinaryExpression(node) && node.operatorToken.kind === ts.SyntaxKind.PlusToken) {
    const left = staticStringTs(node.left, aliases), right = staticStringTs(node.right, aliases);
    return left !== null && right !== null ? left + right : null;
  }
  return null;
}
function inspectEnv(env, label) {
  if (env === undefined) return;
  if (!env || typeof env !== "object" || Array.isArray(env)) fail("Malformed environment declaration in " + label);
  for (const [name, value] of Object.entries(env)) {
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) fail("Malformed environment key in " + label + ": " + name);
    if (value === null || !["string","number","boolean"].includes(typeof value)) fail("Non-literal environment value in " + label + ": " + name);
    const textValue = String(value);
    if (textValue.includes("$" + "{{") || textValue.includes("$(")) fail("Expression-based credential/environment injection in " + label + ": " + name);
    if (name === "PGPASSWORD" || name === "POSTGRES_PASSWORD") {
      if (textValue !== "postgres") fail("Non-disposable PostgreSQL credential in " + label + ": " + name);
      continue;
    }
    if (name === "NEXT_PUBLIC_SUPABASE_ANON_KEY") {
      if (textValue !== "ci-placeholder-not-a-secret") fail("Non-placeholder public Supabase key in " + label);
      continue;
    }
    if (SENSITIVE_ENV_NAME.test(name)) fail("Privileged credential environment declaration in " + label + ": " + name);
  }
}
function parsePsqlArguments(args, label) {
  const names = new Map([["--host","host"],["-h","host"],["--port","port"],["-p","port"],["--dbname","database"],["-d","database"],["--file","file"],["-f","file"],["--username","username"],["-U","username"]]);
  const values = new Map(), positional = [];
  for (let i=0;i<args.length;i+=1) {
    const token=args[i];
    if (token==="--") fail("Ambiguous positional psql arguments in "+label);
    const eq=token.startsWith("--")?token.indexOf("="):-1;
    const option=eq>=0?token.slice(0,eq):token;
    if (names.has(option)) {
      const key=names.get(option), value=eq>=0?token.slice(eq+1):args[++i];
      if (!value || value.startsWith("-")) fail("Missing/ambiguous psql option value for "+option+" in "+label);
      if (values.has(key)) fail("Duplicate/ambiguous psql "+key+" option in "+label);
      if (/^(?:postgres(?:ql)?):\/\//i.test(value) || /(?:^|[,\s])(?:host|hostaddr|port|dbname|user|password|service|sslmode|passfile)\s*=/i.test(value)) fail("PostgreSQL connection string is forbidden in "+label);
      values.set(key,value); continue;
    }
    if (token.startsWith("-")) fail("Unsupported/ambiguous psql option in "+label+": "+token);
    positional.push(token);
  }
  if (positional.length) fail("Positional psql database/user arguments are ambiguous in "+label);
  const host=values.get("host")||"", port=values.get("port")||"", database=values.get("database")||"", sql=values.get("file")||"";
  if (!["127.0.0.1","localhost","::1"].includes(host) || port!=="5432" || !/^[a-z0-9_]+_test$/i.test(database)) fail("psql must target one explicit loopback disposable *_test database in "+label);
  if (!/^scripts\/test-[a-z0-9-]+\.sql$/i.test(sql)) fail("psql restricted to disposable test SQL in "+label);
  return {sql};
}
function traceNodeCommand(root,args,label,visited) {
  let index=1, scriptIndex=-1, testMode=false;
  while(index<args.length) {
    const arg=args[index];
    if(arg==="--"){scriptIndex=index+1;break;}
    const eq=arg.indexOf("="), option=eq>=0?arg.slice(0,eq):arg, value=eq>=0?arg.slice(eq+1):null;
    if(NODE_PRELOAD_OPTIONS.has(option)) {
      const spec=(value!==null?value:args[index+1])?.trim();
      if(!spec||spec.startsWith("-")) fail("Missing/dynamic Node preload for "+option+" in "+label);
      analyzeScript(root,resolveLocal(root,root,spec,label),visited);
      index+=value!==null?1:2; continue;
    }
    if(["-e","--eval","-p","--print"].includes(option)) fail("Inline Node code is forbidden in "+label);
    if(NODE_VALUE_OPTIONS.has(option)) {
      const optionValue=value!==null?value:args[index+1];
      if(!optionValue||optionValue.startsWith("-")) fail("Missing Node option value for "+option+" in "+label);
      index+=value!==null?1:2; continue;
    }
    if(NODE_FLAG_OPTIONS.has(arg)) {
      if(arg==="--test"||arg==="--test-only") testMode=true;
      index+=1; continue;
    }
    if(arg.startsWith("-")) {
      if(eq>=0){index+=1;continue;}
      fail("Unsupported/ambiguous Node option in "+label+": "+arg);
    }
    scriptIndex=index;break;
  }
  if(scriptIndex<0||scriptIndex>=args.length) fail("Dynamic/inline Node execution in "+label);
  const script=args[scriptIndex]?.trim();
  if(!script||script.startsWith("-")||script.includes("$")||!SCRIPT_PATH.test(script)) fail("Dynamic/unsupported Node entrypoint in "+label);
  const targets=[script];
  if(testMode) for(let i=scriptIndex+1;i<args.length;i+=1) if(!args[i].startsWith("-")&&SCRIPT_PATH.test(args[i])) targets.push(args[i]);
  for(const target of targets) analyzeScript(root,resolveLocal(root,root,target,label),visited);
}
function analyzeShell(root, source, label, visited, packageScripts, stack) {
  const substitutions=[...source.matchAll(/\$\(([^()]*)\)/g)];
  if(source.includes("$(")&&!substitutions.length) fail("Nested/unsupported command substitution in "+label);
  for(const match of substitutions) analyzeShell(root,match[1],label+" command substitution",visited,packageScripts,stack);
  source=source.replace(/\$\(([^()]*)\)/g,"__SUBSTITUTION__");
  for(const part of shellParts(source,label)) {
    let args=words(part,label); if(!args.length)continue;
    while(args.length&&/^[A-Za-z_][A-Za-z0-9_]*=/.test(args[0])) {
      const assignment=args.shift(), value=assignment.slice(assignment.indexOf("=")+1);
      if(FORBIDDEN.test(value)||FORBIDDEN_DB.test(value)||/\.(?:mjs|cjs|js|sh)\b/i.test(value)) fail("Shell command assembled through variable in "+label);
    }
    if(!args.length)continue; checkTokens(args,label);
    let cmd=args[0];
    if(cmd.includes("$")||cmd.startsWith("{")||cmd==="__SUBSTITUTION__")fail("Dynamic executable position in "+label+": "+cmd);
    while(["sudo","env","timeout","command","nohup","nice","time"].includes(cmd)) {
      args.shift(); while(args.length&&(args[0].startsWith("-")||/^[A-Za-z_][A-Za-z0-9_]*=/.test(args[0])))args.shift();
      if(!args.length)fail("Incomplete command wrapper in "+label); cmd=args[0];
    }
    const base=path.basename(cmd).toLowerCase();
    if(base==="supabase"||base.startsWith("supabase-"))fail("Supabase executable in "+label);
    if(["prisma","drizzle-kit","knex","sequelize-cli","typeorm","flyway","liquibase"].includes(base))fail("Database migration tool in "+label);
    if(!ALLOWED.has(base))fail("Unsupported executable in "+label+": "+cmd);
    if(base==="npm"&&args[1]&&!["run","ci","audit"].includes(args[1]))fail("Unsupported npm subcommand in "+label+": "+args[1]);
    if(base==="npm"&&args[1]==="run") {
      const name=args[2];
      if(!name||name.includes("$")||!packageScripts||!(name in packageScripts))fail("Dynamic or unresolved npm run in "+label);
      if(stack.includes(name))fail("Recursive npm script alias: "+[...stack,name].join(" -> "));
      analyzeShell(root,packageScripts[name],"package.json script "+name,visited,packageScripts,[...stack,name]);
    } else if(base==="node") traceNodeCommand(root,args,label,visited);
    else if(["bash","sh","python","python3","ruby","pwsh"].includes(base)) {
      const script=args.slice(1).find(x=>!x.startsWith("-"));
      if(!script||script.includes("$")||["-e","-c","-"].includes(script))fail("Dynamic/inline interpreter execution in "+label);
      analyzeScript(root,resolveLocal(root,root,script,label),visited);
    } else if(base==="psql") {
      const parsed=parsePsqlArguments(args.slice(1),label);
      inspectSql(root,safeFile(root,parsed.sql,label),new Set());
    } else if(base==="npx") {
      const target=args.slice(1).find(x=>!x.startsWith("-")&&!/^\d/.test(x));
      if(!["tsc","opennextjs-cloudflare"].includes(target))fail("Unsupported npx executable in "+label+": "+target);
    }
  }
}
function inspectUse(root, spec, workflows, actions, scripts, packageScripts) {
  if (typeof spec !== "string" || spec.includes("${{") || spec.includes("$")) fail("Dynamic action/workflow reference is unsupported");
  if (!spec.startsWith("./") && !spec.startsWith("../")) return;
  const abs = path.resolve(root, spec);
  if (abs.includes(path.sep + ".github" + path.sep + "workflows" + path.sep) && /\.ya?ml$/i.test(abs)) {
    inspectWorkflow(root, safeFile(root, path.relative(root, abs), "reusable workflow"), workflows, actions, scripts, packageScripts);
    return;
  }
  let manifest;
  for (const name of ["action.yml", "action.yaml"]) {
    try { manifest = safeFile(root, path.relative(root, path.join(abs, name)), "local action manifest"); break; } catch {}
  }
  if (!manifest) fail("Local action manifest missing: " + spec);
  if (actions.has(manifest)) return;
  actions.add(manifest);
  const action = yamlFile(manifest);
  inspectEnv(action.env,manifest+" action env");
  if(action.runs)inspectEnv(action.runs.env,manifest+" action runtime env");
  if (action.defaults && action.defaults.run && ((action.defaults.run["working-directory"] && ![".", "./"].includes(action.defaults.run["working-directory"])) || (action.defaults.run.shell && !["bash", "sh"].includes(action.defaults.run.shell)))) fail("Unsupported local action run defaults in " + manifest);
  const using = action.runs && action.runs.using;
  if (using === "composite") inspectSteps(root, action.runs.steps, workflows, actions, scripts, packageScripts, manifest);
  else if (["node16", "node20", "node24"].includes(using)) {
    for (const key of ["main", "pre", "post"]) if (action.runs[key]) analyzeScript(root, resolveLocal(root, path.dirname(manifest), action.runs[key], manifest), scripts);
  } else fail("Unsupported local action runtime in " + manifest + ": " + using);
}
function inspectSteps(root, steps, workflows, actions, scripts, packageScripts, label) {
  if (!Array.isArray(steps)) fail("Steps must be a YAML list in " + label);
  for (const step of steps) {
    if (!step || typeof step !== "object") fail("Malformed step in " + label);
    inspectEnv(step.env,label+" step env");
    if (step["working-directory"] && step["working-directory"] !== "." && step["working-directory"] !== "./") fail("Non-root step working-directory is unsupported in " + label);
    if (step.uses) inspectUse(root, step.uses, workflows, actions, scripts, packageScripts);
    if (step.run !== undefined) {
      if (typeof step.run !== "string") fail("Non-literal run block in " + label);
      if (step.shell && !["bash", "sh"].includes(step.shell)) fail("Unsupported shell in " + label + ": " + step.shell);
      analyzeShell(root, step.run, label + " run step", scripts, packageScripts, []);
    }
  }
}
function inspectWorkflow(root, file, workflows, actions, scripts, packageScripts) {
  if (workflows.has(file)) return;
  workflows.add(file);
  const wf = yamlFile(file);
  inspectEnv(wf.env,file+" workflow env");
  if (wf.defaults && wf.defaults.run && ((wf.defaults.run["working-directory"] && ![".", "./"].includes(wf.defaults.run["working-directory"])) || (wf.defaults.run.shell && !["bash", "sh"].includes(wf.defaults.run.shell)))) fail("Unsupported workflow-level run defaults in " + file);
  if (!wf.jobs || typeof wf.jobs !== "object") fail("Workflow has no jobs mapping: " + file);
  for (const [name, job] of Object.entries(wf.jobs)) {
    if (!job || typeof job !== "object" || Array.isArray(job)) fail("Malformed workflow job in " + file + ": " + name);
    inspectEnv(job.env,file+" job "+name+" env");
    if(job.services&&typeof job.services==="object")for(const [serviceName,service] of Object.entries(job.services))inspectEnv(service?.env,file+" job "+name+" service "+serviceName+" env");
    if (job.defaults && job.defaults.run && ((job.defaults.run["working-directory"] && ![".", "./"].includes(job.defaults.run["working-directory"])) || (job.defaults.run.shell && !["bash", "sh"].includes(job.defaults.run.shell)))) fail("Unsupported job-level run defaults in " + file + " job " + name);
    if (job.uses) inspectUse(root, job.uses, workflows, actions, scripts, packageScripts);
    if (job.steps) inspectSteps(root, job.steps, workflows, actions, scripts, packageScripts, file + " job " + name);
  }
}
export function verifyRepository(repositoryRoot = DEFAULT_ROOT) {
  const root = realpathSync(repositoryRoot);
  const pkg = JSON.parse(read(safeFile(root, "package.json", "package manifest")));
  const packageScripts = pkg.scripts || {};
  const scripts = new Set(), workflows = new Set(), actions = new Set();
  for (const [name, command] of Object.entries(packageScripts)) {
    if (typeof command !== "string") fail("Non-string package script: " + name);
    analyzeShell(root, command, "package.json script " + name, scripts, packageScripts, [name]);
  }
  const workflowDir = path.join(root, ".github", "workflows");
  const files = readdirSync(workflowDir).filter(n => /\.ya?ml$/i.test(n)).sort();
  if (!files.length) fail("No workflow manifests found");
  for (const name of files) inspectWorkflow(root, safeFile(root, path.relative(root, path.join(workflowDir, name)), "workflow"), workflows, actions, scripts, packageScripts);
  try { lstatSync(path.join(workflowDir, "supabase-migrations.yml")); fail("Legacy migration workflow remains"); }
  catch (e) { if (e instanceof MigrationVerifierError) throw e; }
  const sql = read(safeFile(root, "supabase/run_in_sql_editor_all.sql", "SQL Editor bundle"));
  if (!sql.startsWith("-- DEEDLIGHT SECURITY NOTICE: MANUAL SQL EDITOR BUNDLE") || !sql.includes("DO NOT EXECUTE AGAINST ANY HOSTED PROJECT")) fail("Manual SQL Editor risk notice missing");
  return { workflows: files.length, actions: actions.size, scripts: scripts.size };
}
if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  try { process.stdout.write("Migration deny-all repository boundary: PASS " + JSON.stringify(verifyRepository(process.argv[2] || DEFAULT_ROOT)) + "\n"); }
  catch (e) { process.stderr.write("Migration deny-all repository boundary: FAIL " + e.message + "\n"); process.exitCode = 1; }
}
