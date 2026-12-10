import {
  SupabaseIdentityError,
  type DeedlightEnvironment,
} from "./identity";

const TRUSTED_PROJECT_REFS: Record<DeedlightEnvironment, string | null> = {
  // Synthetic, non-provisioned project identity for isolated development and CI.
  development: "aaaaaaaaaaaaaaaaaaaa",
  test: "aaaaaaaaaaaaaaaaaaaa",
  // No preview Supabase project has been independently established.
  preview: null,
  // Pinned to the sole DeedLight project reference present in the existing repository configuration.
  production: "xaipiovflxomcbfwtwmu",
};

export function getTrustedSupabaseProjectRef(environment: DeedlightEnvironment): string {
  const projectRef = TRUSTED_PROJECT_REFS[environment];
  if (!projectRef) {
    throw new SupabaseIdentityError(
      "missing_trusted_project_anchor",
      `No trusted Supabase project anchor is configured for the ${environment} environment.`,
    );
  }
  return projectRef;
}
