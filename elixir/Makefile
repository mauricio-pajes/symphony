.PHONY: help all setup deps build fmt fmt-check lint test coverage ci dialyzer e2e project-checks

MIX ?= mix

help:
	@echo "Targets: setup, deps, fmt, fmt-check, lint, test, coverage, dialyzer, e2e, ci"

setup:
	$(MIX) setup

deps:
	$(MIX) deps.get

build:
	$(MIX) build

fmt:
	$(MIX) format

fmt-check:
	$(MIX) format --check-formatted

lint:
	$(MIX) lint

coverage:
	$(MIX) test --cover

test:
	$(MIX) test

project-checks:
	cd support && python3 -B -m unittest -q test_provider_identity.py test_project_repository.py test_native_api_demo.py
	python3 -B test/support/assigned_qa_pilot.py

dialyzer:
	$(MIX) deps.get
	$(MIX) dialyzer --format short

e2e:
	SYMPHONY_RUN_LIVE_E2E=1 $(MIX) test test/symphony_elixir/live_e2e_test.exs

ci:
	$(MAKE) setup
	$(MAKE) build
	$(MAKE) fmt-check
	$(MAKE) lint
	$(MAKE) project-checks
	$(MAKE) coverage
	$(MAKE) dialyzer

all: ci
