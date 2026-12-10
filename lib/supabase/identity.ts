export type DeedlightEnvironment = "development" | "test" | "preview" | "production";

const ENVIRONMENTS = new Set<DeedlightEnvironment>([
  "development",
  "test",
  "preview",
  "production",
]);

const PROJECT_REF_PATTERN = /^[a-z0-9]{20}$/;

export class SupabaseIdentityError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.name = "SupabaseIdentityError";
    this.code = code;
  }
}

function requireExactValue(value: unknown, name: string): string {
  if (typeof value !== "string" || value.length === 0 || value !== value.trim()) {
    throw new SupabaseIdentityError("missing_or_malformed_value", `${name} is missing or malformed.`);
  }
  return value;
}

export function parseDeedlightEnvironment(value: unknown): DeedlightEnvironment {
  const environment = requireExactValue(value, "DEEDLIGHT_ENVIRONMENT");
  if (!ENVIRONMENTS.has(environment as DeedlightEnvironment)) {
    throw new SupabaseIdentityError("unsupported_environment", "DEEDLIGHT_ENVIRONMENT is unsupported.");
  }
  return environment as DeedlightEnvironment;
}

export function parseSupabaseProjectRef(value: unknown, name: string): string {
  const projectRef = requireExactValue(value, name);
  if (!PROJECT_REF_PATTERN.test(projectRef)) {
    throw new SupabaseIdentityError("invalid_project_ref", `${name} must be a 20-character lowercase project reference.`);
  }
  return projectRef;
}

export function parseCanonicalSupabaseProjectUrl(
  value: unknown,
  projectRef: string,
  name = "Supabase URL",
): string {
  const raw = requireExactValue(value, name);
  const canonical = `https://${projectRef}.supabase.co`;

  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    throw new SupabaseIdentityError("invalid_project_url", `${name} is not a valid canonical Supabase project URL.`);
  }

  if (
    parsed.protocol !== "https:" ||
    parsed.username !== "" ||
    parsed.password !== "" ||
    parsed.port !== "" ||
    parsed.hostname !== `${projectRef}.supabase.co` ||
    parsed.pathname !== "/" ||
    parsed.search !== "" ||
    parsed.hash !== "" ||
    parsed.origin !== canonical ||
    raw !== canonical
  ) {
    throw new SupabaseIdentityError("noncanonical_project_url", `${name} does not match the canonical trusted project URL.`);
  }

  return canonical;
}

export type SupabaseProjectIdentityInput = {
  environment: unknown;
  expectedProjectRef: unknown;
  trustedProjectRef: unknown;
  publicEnvironment: unknown;
  publicExpectedProjectRef: unknown;
  url: unknown;
  serverUrl: unknown;
};

export type SupabaseProjectIdentity = {
  environment: DeedlightEnvironment;
  projectRef: string;
  url: string;
};

export function resolveSupabaseProjectIdentity(
  input: SupabaseProjectIdentityInput,
): SupabaseProjectIdentity {
  const environment = parseDeedlightEnvironment(input.environment);
  const expectedProjectRef = parseSupabaseProjectRef(
    input.expectedProjectRef,
    "SUPABASE_EXPECTED_PROJECT_REF",
  );
  const trustedProjectRef = parseSupabaseProjectRef(
    input.trustedProjectRef,
    "trusted Supabase project reference",
  );

  if (expectedProjectRef !== trustedProjectRef) {
    throw new SupabaseIdentityError("trusted_project_mismatch", "Expected and trusted Supabase project references do not match.");
  }

  const publicEnvironment = parseDeedlightEnvironment(input.publicEnvironment);
  if (publicEnvironment !== environment) {
    throw new SupabaseIdentityError("environment_mismatch", "Server and browser environment classifications do not match.");
  }

  const publicExpectedProjectRef = parseSupabaseProjectRef(
    input.publicExpectedProjectRef,
    "NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF",
  );
  if (publicExpectedProjectRef !== expectedProjectRef) {
    throw new SupabaseIdentityError("browser_project_mismatch", "Browser and server expected Supabase project references do not match.");
  }

  const url = parseCanonicalSupabaseProjectUrl(input.url, expectedProjectRef, "NEXT_PUBLIC_SUPABASE_URL");
  const serverUrl = parseCanonicalSupabaseProjectUrl(input.serverUrl, expectedProjectRef, "SUPABASE_URL");
  if (serverUrl !== url) {
    throw new SupabaseIdentityError("server_url_mismatch", "Browser and server Supabase URLs do not match.");
  }

  return { environment, projectRef: expectedProjectRef, url };
}

export function resolvePublicSupabaseProjectIdentity(input: {
  environment: unknown;
  expectedProjectRef: unknown;
  url: unknown;
}): SupabaseProjectIdentity {
  const environment = parseDeedlightEnvironment(input.environment);
  const projectRef = parseSupabaseProjectRef(
    input.expectedProjectRef,
    "NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF",
  );
  const url = parseCanonicalSupabaseProjectUrl(input.url, projectRef, "NEXT_PUBLIC_SUPABASE_URL");
  return { environment, projectRef, url };
}

export function resolveSupabaseMigrationTarget(input: {
  environment: unknown;
  expectedProjectRef: unknown;
  trustedProjectRef: unknown;
  targetProjectRef: unknown;
  url: unknown;
}): { environment: DeedlightEnvironment; projectRef: string; url: string } {
  const environment = parseDeedlightEnvironment(input.environment);
  const expectedProjectRef = parseSupabaseProjectRef(
    input.expectedProjectRef,
    "SUPABASE_EXPECTED_PROJECT_REF",
  );
  const trustedProjectRef = parseSupabaseProjectRef(
    input.trustedProjectRef,
    "trusted Supabase project reference",
  );
  const targetProjectRef = parseSupabaseProjectRef(
    input.targetProjectRef,
    "SUPABASE_PROJECT_REF",
  );

  if (expectedProjectRef !== trustedProjectRef || targetProjectRef !== expectedProjectRef) {
    throw new SupabaseIdentityError("migration_target_mismatch", "Migration target does not match the independently trusted project identity.");
  }

  const url = parseCanonicalSupabaseProjectUrl(input.url, expectedProjectRef, "SUPABASE_URL");
  return { environment, projectRef: targetProjectRef, url };
}

export function constructAfterIdentityValidation<TIdentity, TResult>(
  resolveIdentity: () => TIdentity,
  construct: (identity: TIdentity) => TResult,
): TResult {
  const identity = resolveIdentity();
  return construct(identity);
}
