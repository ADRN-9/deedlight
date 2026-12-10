export class MigrationDeniedError extends Error {
  constructor() {
    super("MIGRATION_DENIED: migration execution is disabled; no independent authority is configured.");
    this.name = "MigrationDeniedError";
    this.code = "MIGRATION_DENIED";
  }
}

// Deliberately ignores caller input and performs no environment, filesystem,
// executable, subprocess, network, credential, or database access.
export function executeMigration() {
  throw new MigrationDeniedError();
}
