import { readdirSync, readFileSync, lstatSync, realpathSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { parseDocument } from "yaml";
import { parse as parseJs } from "acorn";

const DEFAULT_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const CHILD_APIS = new Set(["spawn", "spawnSync", "exec", "execSync", "execFile", "execFileSync", "fork"]);
const ALLOWED = new Set(["npm", "npx", "node", "bash", "sh", "python", "python3", "ruby", "pwsh", "git", "test", "[", "set", "sudo", "apt-get", "psql", "pg_isready", "opennextjs-cloudflare", "wrangler", "tsc", "next", "echo", "printf", "mkdir", "cp", "mv", "rm", "cat", "grep", "sed", "awk", "sleep"]);
const FORBIDDEN = /(?:^|[/\s])(?:supabase|pg_dump|pg_restore|pg_ctl|pgcli|createdb|dropdb|flyway|liquibase)(?:$|[/\s])/i;
const FORBIDDEN_DB = /(?:^|\s)(?:db\s+(?:push|reset|execute|diff|lint)|migration\s+(?:up|repair|run)|link)(?:$|\s)/i;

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
  if (/\b(?:eval|exec|trap|alias|function)\b|\b(?:bash|sh)\s+-c\b|\$\(|<\(/i.test(source) || source.includes(String.fromCharCode(96))) fail("Unsupported dynamic shell construct in " + label);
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
  const candidates = path.extname(base) ? [base] : [base, ...[".mjs", ".js", ".cjs", ".sh", ".bash", ".py", ".rb", ".ps1", ".cmd", ".bat"].map(e => base + e), path.join(base, "index.js"), path.join(base, "index.mjs")];
  for (const candidate of candidates) {
    try { return safeFile(root, path.relative(root, candidate), label); } catch {}
  }
  fail("Unresolved local reference " + spec + " in " + label);
}
function walk(node, visit) {
  if (!node || typeof node !== "object") return;
  if (typeof node.type === "string") visit(node);
  for (const [key, value] of Object.entries(node)) {
    if (["start", "end", "loc"].includes(key)) continue;
    if (Array.isArray(value)) value.forEach(v => walk(v, visit));
    else if (value && typeof value === "object") walk(value, visit);
  }
}
function analyzeJs(root, file, visited) {
  if (visited.has(file)) return;
  visited.add(file);
  let ast;
  try { ast = parseJs(read(file), { ecmaVersion: "latest", sourceType: "module", allowHashBang: true }); }
  catch (e) { fail("Cannot parse reachable JS " + path.relative(root, file) + ": " + e.message); }
  const imports = [];
  walk(ast, node => {
    if (["ImportDeclaration", "ExportNamedDeclaration", "ExportAllDeclaration"].includes(node.type) && node.source) {
      const spec = node.source.value;
      if (typeof spec !== "string") fail("Non-static import in " + path.relative(root, file));
      if (["child_process", "node:child_process", "module", "node:module"].includes(spec)) fail("Child-process/module loader import in " + path.relative(root, file));
      if (spec.startsWith(".")) imports.push(spec);
    }
    if (node.type === "ImportExpression") {
      if (node.source.type !== "Literal" || typeof node.source.value !== "string") fail("Computed dynamic import in " + path.relative(root, file));
      const spec = node.source.value;
      if (["child_process", "node:child_process", "module", "node:module"].includes(spec)) fail("Dynamic process/module import in " + path.relative(root, file));
      if (spec.startsWith(".")) imports.push(spec);
    }
    if (node.type === "CallExpression" && node.callee.type === "Identifier" && node.callee.name === "require") {
      const arg = node.arguments[0];
      if (!arg || arg.type !== "Literal" || typeof arg.value !== "string") fail("Computed require() in " + path.relative(root, file));
      if (["child_process", "node:child_process", "module", "node:module"].includes(arg.value)) fail("Child-process/module loader require in " + path.relative(root, file));
      if (arg.value.startsWith(".")) imports.push(arg.value);
    }
    if (node.type === "CallExpression" && node.callee.type === "Identifier" && CHILD_APIS.has(node.callee.name)) fail("Child-process API " + node.callee.name + " in " + path.relative(root, file));
    if (node.type === "CallExpression" && node.callee.type === "Identifier" && ["eval", "Function"].includes(node.callee.name)) fail("Dynamic code execution in " + path.relative(root, file));
    if (node.type === "CallExpression" && node.callee.type === "MemberExpression" && node.callee.object.type === "Identifier" && node.callee.object.name === "process" && node.callee.property.type === "Identifier" && node.callee.property.name === "getBuiltinModule") {
      const arg = node.arguments[0];
      if (!arg || arg.type !== "Literal" || typeof arg.value !== "string") fail("Computed builtin module lookup in " + path.relative(root, file));
      if (arg.value.includes("child_process") || arg.value === "module") fail("Process/module loader API in " + path.relative(root, file));
    }
    if (node.type === "CallExpression" && node.callee.type === "MemberExpression" && node.callee.object.type === "Identifier" && ["Bun", "Deno"].includes(node.callee.object.name) && node.callee.property.type === "Identifier" && ["spawn", "Command", "run"].includes(node.callee.property.name)) fail("Alternate process execution API in " + path.relative(root, file));
  });
  for (const spec of imports) analyzeScript(root, resolveLocal(root, path.dirname(file), spec, path.relative(root, file)), visited);
}
function analyzeScript(root, file, visited) {
  if (visited.has(file)) return;
  const ext = path.extname(file).toLowerCase();
  if ([".mjs", ".js", ".cjs"].includes(ext)) return analyzeJs(root, file, visited);
  visited.add(file);
  const source = read(file);
  if ([".py", ".rb", ".ps1", ".cmd", ".bat"].includes(ext)) {
    if (/\b(?:subprocess|Popen|os\.system|Process\.Start|Invoke-Expression|Start-Process)\b/i.test(source) || /\b(?:import|require)\s*[\('"]?\s*(?:subprocess|child_process)/i.test(source)) fail("Process execution API in unsupported script " + path.relative(root, file));
    if (/\b(?:supabase|pg_dump|pg_restore|flyway|liquibase)\b/i.test(source) || /\bdb\s+(?:push|reset|execute)\b/i.test(source)) fail("Migration/database token in " + path.relative(root, file));
    return;
  }
  analyzeShell(root, source, path.relative(root, file), visited, null, []);
}
function analyzeShell(root, source, label, visited, packageScripts, stack) {
  for (const part of shellParts(source, label)) {
    let args = words(part, label);
    if (!args.length) continue;
    while (args.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(args[0])) {
      const assignment = args.shift();
      const value = assignment.slice(assignment.indexOf("=") + 1);
      if (FORBIDDEN.test(value) || FORBIDDEN_DB.test(value) || /\.(?:mjs|cjs|js|sh)\b/i.test(value)) fail("Shell command assembled through variable in " + label);
    }
    if (!args.length) continue;
    checkTokens(args, label);
    let cmd = args[0];
    if (cmd.includes("$") || cmd.startsWith("{")) fail("Dynamic executable position in " + label + ": " + cmd);
    while (["sudo", "env", "timeout", "command", "nohup", "nice", "time"].includes(cmd)) {
      args.shift();
      while (args.length && (args[0].startsWith("-") || /^[A-Za-z_][A-Za-z0-9_]*=/.test(args[0]))) args.shift();
      if (!args.length) fail("Incomplete command wrapper in " + label);
      cmd = args[0];
    }
    const base = path.basename(cmd).toLowerCase();
    if (base === "supabase" || base.startsWith("supabase-")) fail("Supabase executable in " + label);
    if (["prisma", "drizzle-kit", "knex", "sequelize-cli", "typeorm", "flyway", "liquibase"].includes(base)) fail("Database migration tool in " + label);
    if (!ALLOWED.has(base)) fail("Unsupported executable in " + label + ": " + cmd);
    if (base === "npm" && args[1] === "run") {
      const name = args[2];
      if (!name || name.includes("$") || !packageScripts || !(name in packageScripts)) fail("Dynamic or unresolved npm run in " + label);
      if (stack.includes(name)) fail("Recursive npm script alias: " + [...stack, name].join(" -> "));
      analyzeShell(root, packageScripts[name], "package.json script " + name, visited, packageScripts, [...stack, name]);
    } else if (base === "node") {
      for (let i = 1; i < args.length; i += 1) {
        const option = args[i];
        if (option.startsWith("--import=") || option.startsWith("--require=") || option.startsWith("--loader=")) {
          const spec = option.slice(option.indexOf("=") + 1);
          analyzeScript(root, resolveLocal(root, root, spec, label), visited);
        } else if (["--import", "--require", "--loader"].includes(option)) {
          const spec = args[++i];
          if (!spec || spec.startsWith("-")) fail("Dynamic Node preload in " + label);
          analyzeScript(root, resolveLocal(root, root, spec, label), visited);
        }
      }
      const testMode = args.includes("--test");
      const targets = args.slice(1).filter(a => !a.startsWith("-") && /\.(?:mjs|cjs|js)$/i.test(a));
      if (!targets.length) fail("Dynamic/inline Node execution in " + label);
      for (const script of (testMode ? targets : [targets[0]])) {
        if (script.includes("$")) fail("Dynamic Node script path in " + label);
        analyzeScript(root, resolveLocal(root, root, script, label), visited);
      }
    } else if (["bash", "sh", "python", "python3", "ruby", "pwsh"].includes(base)) {
      const script = args.slice(1).find(a => !a.startsWith("-"));
      if (!script || script.includes("$") || ["-e", "-c", "-"].includes(script)) fail("Dynamic/inline interpreter execution in " + label);
      analyzeScript(root, resolveLocal(root, root, script, label), visited);
    } else if (base === "psql") {
      const i = args.findIndex(a => a === "--file" || a === "-f");
      const sql = i < 0 ? "" : args[i + 1] || "";
      if (!/^scripts\/test-[a-z0-9-]+\.sql$/i.test(sql)) fail("psql restricted to disposable test SQL in " + label);
      safeFile(root, sql, label);
    } else if (base === "npx") {
      const target = args.find(a => !a.startsWith("-") && !/^\d/.test(a));
      if (!target || /supabase|migrat|prisma|drizzle|knex|flyway|liquibase/i.test(target)) fail("Unsupported/migration-capable npx command in " + label);
    }
  }
}
function inspectUse(root, spec, workflows, actions, scripts, packageScripts) {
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
  if (!wf.jobs || typeof wf.jobs !== "object") fail("Workflow has no jobs mapping: " + file);
  for (const [name, job] of Object.entries(wf.jobs)) {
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
