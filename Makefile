.PHONY: test-e2e test-e2e-extended test-addons-e2e test-e2e-lib

test-e2e:
	PROFILE=core _tests/platform-e2e.sh

test-e2e-extended:
	PROFILE=extended _tests/platform-e2e.sh

test-addons-e2e:
	PROFILE=extended E2E_ONLY=install,seed-cli,addons _tests/platform-e2e.sh

test-e2e-lib:
	bash _tests/test_e2e_lib.sh
