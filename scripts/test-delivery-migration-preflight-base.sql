\set ON_ERROR_STOP on
\ir test-disposable-database-preflight.sql

\ir test-delivery-reliability-terminals.sql
\ir ../supabase/migrations/202609230021_gentle_delivery_transport.sql

create or replace function public.record_invitation_acceptance(
  p_invited_user_id uuid,
  p_code text
)
returns boolean
language sql
security definer
as $invitation_fixture$
  select false;
$invitation_fixture$;

\ir ../supabase/migrations/202612040023_atomic_delivery_transport_authorization.sql
