\if :{?deedlight_disposable_test}
\else
  \echo 'Refusing DeedLight test SQL: explicit disposable-test opt-in is required.'
  select 1 / 0;
\endif

\if :deedlight_disposable_test
\else
  \echo 'Refusing DeedLight test SQL: disposable-test opt-in must be true.'
  select 1 / 0;
\endif

\if :{?deedlight_expected_database}
\else
  \echo 'Refusing DeedLight test SQL: expected database name is required.'
  select 1 / 0;
\endif

select case
  when current_database() = :'deedlight_expected_database'
   and current_database() in (
     'deedlight_test',
     'deedlight_reliability_test',
     'deedlight_transport_test',
     'deedlight_migration_order_test'
   )
   and current_setting('server_version_num')::integer between 160000 and 169999
   and (
     select shobj_description(oid, 'pg_database')
     from pg_database
     where datname = current_database()
   ) = 'DEEDLIGHT_DISPOSABLE_TEST_ONLY'
  then 'true'
  else 'false'
end as deedlight_test_database_safe
\gset

\if :deedlight_test_database_safe
\else
  \echo 'Refusing DeedLight test SQL: database identity, PostgreSQL version, or disposable marker is not approved.'
  select 1 / 0;
\endif
