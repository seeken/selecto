#!/bin/sh
set -eu
SELECTO_RUN_DB_TESTS=0 mix test \
  test/query_eager_validation_test.exs test/selecto_parameter_placeholder_test.exs \
  test/domain_v3_tenant_isolation_test.exs test/domain_v3_write_limits_test.exs \
  test/domain_v3_tenant_bytes_test.exs test/domain_v3_all_tenants_test.exs \
  test/selecto_tenant_test.exs test/selecto_write_authorization_test.exs
